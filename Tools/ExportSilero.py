#!/usr/bin/env python3
"""Export the 16 kHz Silero VAD 6.2.0 parameters for Lookout.

The bundled model is ready for normal builds. To reproduce it, install numpy
and onnx, then run this script with the path of silero_vad_16k_op15.onnx from
the silero-vad==6.2.0 wheel (silero_vad/data/). No model code is executed.
"""

import argparse
import hashlib
from pathlib import Path

import numpy as np
import onnx

SOURCE_SHA256 = "7ed98ddbad84ccac4cd0aeb3099049280713df825c610a8ed34543318f1b2c49"


def export(source: Path, destination: Path) -> None:
    raw = source.read_bytes()
    if hashlib.sha256(raw).hexdigest() != SOURCE_SHA256:
        raise ValueError("Expected silero_vad_16k_op15.onnx from silero-vad 6.2.0")
    graph = onnx.load_model_from_string(raw).graph
    tensors = {item.name: onnx.numpy_helper.to_array(item) for item in graph.initializer}
    data = bytearray(b"SVAD620\n")

    def add(tensor):
        data.extend(tensor.astype("<f4", copy=False).tobytes(order="C"))

    add(tensors["model.stft.forward_basis_buffer"])
    for i in range(4):
        prefix = f"model.encoder.{i}.reparam_conv."
        # Each frame is contiguous in Swift. Each kernel row thus spans
        # previous, current, and next frame in time-major order.
        add(tensors[prefix + "weight"].transpose(0, 2, 1))
        add(tensors[prefix + "bias"])

    # Keep PyTorch's input, forget, candidate, output gate order.
    rnn = "model.decoder.rnn."
    add(tensors[rnn + "weight_ih"])
    add(tensors[rnn + "weight_hh"])
    add(tensors[rnn + "bias_ih"] + tensors[rnn + "bias_hh"])
    add(tensors["model.decoder.decoder.2.weight"])
    add(tensors["model.decoder.decoder.2.bias"])
    destination.write_bytes(data)
    print(f"{hashlib.sha256(data).hexdigest()}  {destination}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("onnx", type=Path)
    parser.add_argument("-o", "--output", type=Path,
                        default=Path(__file__).resolve().parents[1] / "Resources/Silero16k.bin")
    args = parser.parse_args()
    export(args.onnx, args.output)
