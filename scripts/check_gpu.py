"""Quick check that PyTorch sees the RTX 5060 and can actually compute on it."""
import time
import torch

print("PyTorch", torch.__version__, "| CUDA build", torch.version.cuda)
print("GPU available:", torch.cuda.is_available())
if torch.cuda.is_available():
    print("GPU:", torch.cuda.get_device_name(0), "| compute capability", torch.cuda.get_device_capability(0))
    print("Supported archs in this build:", torch.cuda.get_arch_list())
    a = torch.randn(4096, 4096, device="cuda")
    torch.cuda.synchronize()
    t = time.time()
    for _ in range(20):
        a @ a
    torch.cuda.synchronize()
    tflops = 20 * 2 * 4096**3 / (time.time() - t) / 1e12
    print(f"Matrix-multiply speed test: {tflops:.1f} TFLOPS (fp32) -> GPU works")
