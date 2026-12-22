"""Cloud Run entry point. Secrets are injected by the service identity."""
import logging
import os
import re

from ai_backend import OpenAIBackend, load_config
from cloud_pairing import FirestorePairingRelay
from server import AsterServer, ROOT


def create_server(environ=None, relay_factory=FirestorePairingRelay):
    env = os.environ if environ is None else environ
    setup_code = env.get("ASTER_OWNER_SETUP_CODE", "")
    origins = tuple(value.strip() for value in env.get("ASTER_ALLOWED_ORIGINS", "").split(",") if value.strip())
    hosts = tuple(value.strip() for value in env.get("ASTER_ALLOWED_HOSTS", "").split(",") if value.strip())
    project = env.get("ASTER_FIRESTORE_PROJECT") or env.get("GOOGLE_CLOUD_PROJECT")
    namespace = env.get("ASTER_FIRESTORE_NAMESPACE", "aster-runtime")
    if not project or not re.fullmatch(r"[a-z][a-z0-9-]{4,61}[a-z0-9]", project):
        raise ValueError("Set ASTER_FIRESTORE_PROJECT for durable hosted pairing")
    if not re.fullmatch(r"[A-Za-z][A-Za-z0-9_-]{0,63}", namespace):
        raise ValueError("Invalid Firestore namespace")
    port = int(env.get("PORT", "8080"))
    if not 1 <= port <= 65535:
        raise ValueError("PORT must be between 1 and 65535")
    # Validate private access and HTTPS origins before touching cloud storage.
    from server import CompanionAccess, hosted_origins
    CompanionAccess(setup_code)
    hosted_origins(origins)
    relay = relay_factory(project=project, database=env.get("ASTER_FIRESTORE_DATABASE", "(default)"),
                          namespace=namespace)
    # Firebase Hosting closes backend requests at 60 seconds. Leave room for
    # proxy transport and returning a useful timeout instead of partial success.
    backend = OpenAIBackend(load_config(ROOT, environ=env), max_total_seconds=50)
    return AsterServer(ROOT, port, backend, host="0.0.0.0", hosted=True,
                       allowed_origins=origins, allowed_hosts=hosts,
                       owner_setup_code=setup_code, pairing=relay)


def main():
    # Library RPC logs may contain the private durable projection; opt out even
    # if an inherited SDK logging scope was accidentally set in deployment.
    os.environ.pop("GOOGLE_SDK_PYTHON_LOGGING_SCOPE", None)
    google_logger = logging.getLogger("google")
    google_logger.setLevel(logging.CRITICAL + 1)
    google_logger.handlers.clear()
    google_logger.addHandler(logging.NullHandler())
    google_logger.propagate = False
    try:
        server = create_server()
    except Exception:
        raise SystemExit("Aster could not start. Check hosted access, origins and durable storage configuration.") from None
    print("Aster hosted service is ready.", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
