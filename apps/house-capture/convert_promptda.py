"""Convert Prompt Depth Anything (small) to Core ML for Clarity Site's Sharpen model.
Inputs: image 1x3x476x630 (RGB 0..1, the 640x480 ARKit camera frame resized), lidar 1x1x192x256 (metres).
Output: depth 1x1x476x630 (metres).   usage: python convert_promptda.py <PromptDA repo> <model.ckpt> <out.mlpackage>"""
import sys, torch, numpy as np
sys.path.insert(0, sys.argv[1])
from promptda.promptda import PromptDA
H, W = 476, 630
m = PromptDA(encoder='vits', ckpt_path=sys.argv[2]).eval()
vit = m.pretrained
with torch.no_grad():  # fixed input size: pre-compute the position embedding (avoids bicubic resize in Core ML)
    pe = vit.interpolate_pos_encoding(torch.zeros(1, (H // 14) * (W // 14) + 1, vit.embed_dim), H, W).clone()
vit.interpolate_pos_encoding = lambda x, w, h: pe
def normalize(p):
    lo = p.amin(dim=(2, 3), keepdim=True); hi = p.amax(dim=(2, 3), keepdim=True)
    return (p - lo) / (hi - lo + 1e-6), lo, hi
m.normalize = normalize
class Wrap(torch.nn.Module):
    """same as PromptDA.forward, with the image size fixed (no traced shape maths)"""
    def __init__(s, m): super().__init__(); s.m = m
    def forward(s, image, lidar):
        m = s.m
        p, lo, hi = normalize(lidar)
        feats = m.pretrained.get_intermediate_layers((image - m._mean) / m._std, m.model_config['layer_idxs'], return_class_token=True)
        d = m.depth_head(feats, H // 14, W // 14, p)
        return d * (hi - lo) + lo
w = Wrap(m).eval()
x = torch.rand(1, 3, H, W); p = torch.rand(1, 1, 192, 256) * 3 + 0.5
tr = torch.jit.trace(w, (x, p))
if len(sys.argv) > 4:  # check against the original model
    ref = PromptDA(encoder='vits', ckpt_path=sys.argv[2]).eval()
    with torch.no_grad(): print("max diff", (tr(x, p) - ref.predict(x, p)).abs().max().item())
import coremltools as ct
# numpy 2 can't int() a length-1 array: fold such constants as a scalar
import coremltools.converters.mil.frontend.torch.ops as _ops
from coremltools.converters.mil import Builder as _mb
_orig_cast = _ops._cast
def _cast(context, node, dtype, dtype_name):
    x = _ops._get_inputs(context, node, expected=1)[0]
    if x.can_be_folded_to_const() and np.ndim(x.val) > 0 and np.size(x.val) == 1:
        context.add(_mb.const(val=dtype(np.asarray(x.val).reshape(-1)[0]), name=node.name), node.name); return
    return _orig_cast(context, node, dtype, dtype_name)
_ops._cast = _cast
ml = ct.convert(tr, inputs=[ct.TensorType(name="image", shape=x.shape), ct.TensorType(name="lidar", shape=p.shape)],
                outputs=[ct.TensorType(name="depth")], minimum_deployment_target=ct.target.iOS17,
                compute_precision=ct.precision.FLOAT16, convert_to="mlprogram")
ml.short_description = "Prompt Depth Anything small (Apache-2.0): LiDAR-prompted metric depth"
ml.save(sys.argv[3]); print("saved", sys.argv[3])
