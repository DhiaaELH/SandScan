"""Count the multiply-accumulate operations (MACs) of a .tflite model, split by layer type.
Used to estimate speed on boards we don't have, calibrated on Espressif's published timings.
Usage: python scripts/tflite_macs.py model.tflite"""
import sys

import numpy as np


def count_macs(path):
    # read the flatbuffer directly (works for old files the new runtime refuses to load)
    from tensorflow.lite.python import schema_py_generated as fb
    m = fb.Model.GetRootAsModel(open(path, "rb").read(), 0)
    names = {v: k for k, v in fb.BuiltinOperator.__dict__.items() if not k.startswith("_")}
    g = m.Subgraphs(0)
    shapes = {i: g.Tensors(i).ShapeAsNumpy() for i in range(g.TensorsLength())}
    out = {"conv": 0, "depthwise": 0, "fc": 0, "other_ops": 0}
    for k in range(g.OperatorsLength()):
        op = g.Operators(k)
        oc = m.OperatorCodes(op.OpcodeIndex())
        code = max(oc.BuiltinCode(), oc.DeprecatedBuiltinCode())
        name, ins, outs = names.get(code, str(code)), op.InputsAsNumpy(), op.OutputsAsNumpy()
        if name in ("CONV_2D", "DEPTHWISE_CONV_2D", "FULLY_CONNECTED"):
            o = int(np.prod(shapes[outs[0]]))
            w = shapes[ins[1]]
            if name == "CONV_2D":
                out["conv"] += o * int(w[1] * w[2] * w[3])
            elif name == "DEPTHWISE_CONV_2D":
                out["depthwise"] += o * int(w[1] * w[2])
            else:
                out["fc"] += o * int(w[-1])
        else:
            out["other_ops"] += 1
    out["total"] = out["conv"] + out["depthwise"] + out["fc"]
    return out


if __name__ == "__main__":
    for p in sys.argv[1:]:
        m = count_macs(p)
        print(f"{p}: {m['total'] / 1e6:.2f} M MACs (conv {m['conv'] / 1e6:.2f}, depthwise {m['depthwise'] / 1e6:.2f}, "
              f"fc {m['fc'] / 1e6:.3f}), {m['other_ops']} other ops")
