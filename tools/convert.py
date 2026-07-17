"""Convert InsightFace ArcFace (w600k_r50) ONNX model to CoreML.

Input:  112x112 aligned face crop, RGB.
The ONNX model expects (x - 127.5) / 127.5 normalization, NCHW float.
We bake that into the CoreML preprocessing so Swift can pass a CVPixelBuffer.
Output: 512-d embedding.
"""
import numpy as np
import torch
import onnx2torch
import coremltools as ct

onnx_path = "tools/recognition.onnx"
out_path = "tools/ArcFace.mlpackage"

torch_model = onnx2torch.convert(onnx_path)
torch_model.eval()

example = torch.rand(1, 3, 112, 112)
traced = torch.jit.trace(torch_model, example)

# scale/bias: (x*scale + bias) applied per channel; want (x-127.5)/127.5
mlmodel = ct.convert(
    traced,
    inputs=[ct.ImageType(name="face", shape=(1, 3, 112, 112),
                         scale=1/127.5, bias=[-1.0, -1.0, -1.0],
                         color_layout=ct.colorlayout.RGB)],
    outputs=[ct.TensorType(name="embedding")],
    minimum_deployment_target=ct.target.macOS14,
    compute_units=ct.ComputeUnit.ALL,
)

# sanity check: cosine similarity between torch and coreml on a test image
from PIL import Image
rng = np.random.default_rng(0)
img = rng.integers(0, 255, (112, 112, 3), dtype=np.uint8)
pil = Image.fromarray(img)
with torch.no_grad():
    x = (torch.from_numpy(img).permute(2, 0, 1).float().unsqueeze(0) - 127.5) / 127.5
    ref = torch_model(x).numpy().ravel()
got = mlmodel.predict({"face": pil})["embedding"].ravel()
cos = float(np.dot(ref, got) / (np.linalg.norm(ref) * np.linalg.norm(got)))
print("cosine(torch, coreml) =", round(cos, 5))
assert cos > 0.995, "conversion mismatch"

mlmodel.save(out_path)
print("saved", out_path)
