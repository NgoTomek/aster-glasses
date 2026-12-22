"""Convert bge-small-en-v1.5 to Core ML (fp16, fixed 64 tokens, CLS pooling + L2 norm) and write the
pre-tokenised query ids for the Swift latency probe (coreml_probe.swift). Tokenising in Swift would use the
same WordPiece vocab; it is excluded from the timed path here.
Output: bge_small.mlpackage (in the scratch dir given as argv[1]), tokens.json, coreml_parity.json"""
import json, sys, numpy as np, torch, coremltools as ct
from transformers import AutoTokenizer, AutoModel
OUTDIR = sys.argv[1]; L = 64; HF = "BAAI/bge-small-en-v1.5"
QP = "Represent this sentence for searching relevant passages: "
tok = AutoTokenizer.from_pretrained(HF); base = AutoModel.from_pretrained(HF, attn_implementation="eager").eval()
class Wrap(torch.nn.Module):
    def __init__(s, m): super().__init__(); s.m = m
    def forward(s, ids, mask):
        # additive mask built here with -1e4 (fp16-safe); transformers' own uses finfo.min, which overflows to NaN in fp16
        ext = (1.0 - mask[:, None, None, :].float()) * -1e4
        h = s.m.encoder(s.m.embeddings(input_ids=ids), attention_mask=ext, return_dict=False)[0][:, 0]
        return torch.nn.functional.normalize(h, dim=-1)
w = Wrap(base).eval()
ex = tok(["hello world"], padding="max_length", max_length=L, return_tensors="pt")
tr = torch.jit.trace(w, (ex["input_ids"].int(), ex["attention_mask"].int()))
ml = ct.convert(tr, inputs=[ct.TensorType(name="ids", shape=(1, L), dtype=np.int32), ct.TensorType(name="mask", shape=(1, L), dtype=np.int32)],
                outputs=[ct.TensorType(name="emb")], minimum_deployment_target=ct.target.iOS17, compute_precision=ct.precision.FLOAT16)
ml.save(f"{OUTDIR}/bge_small.mlpackage")
T = json.load(open("texts.json"))
rows = []
for kind, xs, p in (("m", T["memories"], ""), ("q", T["queries"], QP)):
    for x in xs:
        e = tok([p + x["text"]], padding="max_length", truncation=True, max_length=L, return_tensors="np")
        rows.append({"key": f"{kind}:{x['id']}", "ids": e["input_ids"][0].astype(int).tolist(), "mask": e["attention_mask"][0].astype(int).tolist()})
json.dump(rows, open("tokens.json", "w"))
# parity: Core ML (Mac) vs PyTorch fp32 on all texts
cos = []
for r in rows:
    a = ml.predict({"ids": np.array([r["ids"]], dtype=np.int32), "mask": np.array([r["mask"]], dtype=np.int32)})["emb"][0]
    with torch.no_grad(): b = w(torch.tensor([r["ids"]]).int(), torch.tensor([r["mask"]]).int())[0].numpy()
    cos.append(float(np.dot(a, b) / np.linalg.norm(a) / np.linalg.norm(b)))
json.dump({"min_cos_coreml_vs_torch": min(cos), "mean": float(np.mean(cos)), "n": len(cos), "seq_len": L}, open("coreml_parity.json", "w"))
print("parity min cos", min(cos), "max tokens used", max(sum(r["mask"]) for r in rows))
