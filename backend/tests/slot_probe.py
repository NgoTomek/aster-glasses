"""Plays the busy machine for the routes that free their slot before the reply (7241863's test, shared).

A client sends its next request as soon as it has read a reply. A route that frees its slot only after the reply has
gone out (in a finally) can still hold it then, on a machine where the handler thread loses the CPU right after its
reply, and the next request gets a 429 busy for nothing. SlotProbe makes that moment deterministic: once a handler
thread has started its reply (Handler.send_response), a release made on that same thread waits until the client has
looked (at most 5 s). A route that frees its slot before the first byte of its reply never waits. The mark is per
handler thread, so a request that overlaps another one (it holds a slot, or it is refused) never moves its timing.

LeavingPhone and wait_free cover the other half: a request whose phone leaves during its upstream call gets no reply,
so nothing frees its slot before a reply, and its handler's finally must."""
import contextlib
import socket
import threading
import time
from unittest.mock import patch

from ai_backend import BackendError
from server import Handler


class SlotProbe:
    def __init__(self):
        self.looked = threading.Event()
        self._thread = threading.local()

    @contextlib.contextmanager
    def replies(self):
        """While open, each handler thread is marked once it starts its reply."""
        send_response = Handler.send_response
        marks = self._thread

        def replying(handler, *args, **kwargs):
            marks.replied = True
            send_response(handler, *args, **kwargs)

        with patch.object(Handler, "send_response", replying):
            yield self

    def after_reply(self, release):
        """`release`, except that on a thread that has started its reply it first waits until the client has looked."""
        def release_once_the_client_has_looked(*args, **kwargs):
            if getattr(self._thread, "replied", False):
                self.looked.wait(5)
            return release(*args, **kwargs)
        return release_once_the_client_has_looked

    def slots(self, semaphore):
        """A stand-in for the server's `semaphore`: the same acquire, and after_reply's release."""
        return _ProbedSlots(semaphore.acquire, self.after_reply(semaphore.release))

    def reply_and_look(self, send, look):
        """send() (a request, read to its end), then look() at once (the slots, or the next request), then let any
        release that waited for the client go. Returns both results."""
        self.looked.clear()
        try:
            reply = send()
            return reply, look()
        finally:
            self.looked.set()


class _ProbedSlots:
    def __init__(self, acquire, release):
        self.acquire = acquire
        self.release = release


def free_slots(semaphore, size):
    """How many of the `size` slots of `semaphore` are free right now (each is taken without blocking and given back)."""
    taken = sum(1 for _ in range(size) if semaphore.acquire(blocking=False))
    for _ in range(taken):
        semaphore.release()
    return taken


def wait_free(semaphore, size, timeout=5):
    """free_slots once all `size` slots are free, or after `timeout` s: a request that sends no reply frees its slot in
    its handler's finally, a moment after its phone has left."""
    deadline = time.monotonic() + timeout
    free = free_slots(semaphore, size)
    while free < size and time.monotonic() < deadline:
        time.sleep(0.01)
        free = free_slots(semaphore, size)
    return free


class LeavingPhone:
    """A route's upstream call (put in place of the backend method) whose phone leaves while it runs. post() sends the
    request over a raw connection and closes it once the call has started; the route's client-gone monitor then
    cancels the call, which raises request_cancelled as the backend does, or returns `answer` (one that came back as the
    phone left). Either way the route sends no reply. `cancelled` says whether the cancel came (within 5 s)."""

    def __init__(self, answer=None):
        self.answer = answer
        self.started = threading.Event()
        self.cancelled = False

    def __call__(self, *args, cancel_event, **kwargs):
        self.started.set()
        self.cancelled = cancel_event.wait(5)
        if self.answer is None:
            raise BackendError("request_cancelled", "The request was cancelled.", 499)
        return dict(self.answer)

    def post(self, port, path, headers, body):
        """Sends the request, waits until the call has started (a failure after 5 s) and leaves: closes the connection."""
        connection = socket.create_connection(("127.0.0.1", port), timeout=5)
        head = "".join(f"{name}: {value}\r\n" for name, value in headers.items())
        try:
            connection.sendall(f"POST {path} HTTP/1.1\r\n{head}Content-Length: {len(body)}\r\n\r\n".encode() + body)
            if not self.started.wait(5):
                raise AssertionError(f"{path}: the route never started its upstream call")
        finally:
            connection.close()
