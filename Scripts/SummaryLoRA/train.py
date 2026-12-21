# /// script
# requires-python = ">=3.12,<3.13"
# dependencies = ["mlx==0.33.0", "mlx-lm==0.32.2", "gguf==0.19.0", "numpy==2.5.5"]
# ///
"""Rebuild the local summary adapter on Apple silicon after running swift build.

uv run Scripts/SummaryLoRA/train.py /path/to/Qwen3.5-0.8B-Q4_K_M.gguf /tmp/summary.gguf

The second path is a new candidate file. Run SummaryModelTests with VEIL_TEST_QWEN
pointing to the base GGUF after replacing the bundled candidate. The app uses
scale 0.8. Keep the synthetic prompt templates fixed when reproducing this run.
"""

import hashlib
import json
import subprocess
import sys
import tempfile
from pathlib import Path

import gguf
import mlx.core as mx
import mlx.optimizers as optim
import numpy as np
from mlx import nn
from mlx_lm.models.qwen3_5 import TextModel, TextModelArgs
from mlx_lm.tuner.lora import LoRALinear

names = {
    "attn_norm": "input_layernorm",
    "post_attention_norm": "post_attention_layernorm",
    "ffn_down": "mlp.down_proj",
    "ffn_up": "mlp.up_proj",
    "ffn_gate": "mlp.gate_proj",
    "attn_q": "self_attn.q_proj",
    "attn_k": "self_attn.k_proj",
    "attn_v": "self_attn.v_proj",
    "attn_output": "self_attn.o_proj",
    "attn_q_norm": "self_attn.q_norm",
    "attn_k_norm": "self_attn.k_norm",
    "attn_gate": "linear_attn.in_proj_z",
    "attn_qkv": "linear_attn.in_proj_qkv",
    "ssm_alpha": "linear_attn.in_proj_a",
    "ssm_beta": "linear_attn.in_proj_b",
    "ssm_conv1d": "linear_attn.conv1d",
    "ssm_norm": "linear_attn.norm",
    "ssm_out": "linear_attn.out_proj",
}


def load(path):
    m = gguf.GGUFReader(path)
    args = TextModelArgs(
        model_type="qwen3_5",
        hidden_size=1024,
        intermediate_size=3584,
        num_hidden_layers=24,
        num_attention_heads=8,
        num_key_value_heads=2,
        head_dim=256,
        linear_num_value_heads=16,
        linear_num_key_heads=16,
        linear_key_head_dim=128,
        linear_value_head_dim=128,
        vocab_size=248320,
        tie_word_embeddings=True,
        rope_parameters={"type": "default", "rope_theta": 10000000, "partial_rotary_factor": 0.25},
    )
    model = TextModel(args)
    weights = []
    for t in m.tensors:
        w = gguf.dequantize(t.data, t.tensor_type)
        if t.name.startswith("blk."):
            _, i, suffix = t.name.split(".", 2)
            if suffix == "ssm_a":
                suffix = "linear_attn.A_log"
                w = np.log(-w)
            elif suffix == "ssm_dt.bias":
                suffix = "linear_attn.dt_bias"
            else:
                suffix = names[suffix.split(".")[0]] + ".weight"
                if suffix == "linear_attn.conv1d.weight":
                    w = w[:, :, None]
            key = f"model.layers.{i}.{suffix}"
        else:
            key = {"token_embd.weight": "model.embed_tokens.weight", "output_norm.weight": "model.norm.weight"}[
                t.name
            ]
        weights.append((key, mx.array(w, dtype=mx.bfloat16)))
        mx.eval(weights[-1][1])
    model.load_weights(weights)
    model.freeze()
    model.eval()
    return model


def samples(path):
    directory = Path(__file__).resolve().parent
    framework = directory.parents[1] / ".build/artifacts/veil-macos/llama/llama.xcframework/macos-arm64_x86_64"
    with tempfile.TemporaryDirectory() as temp:
        executable = Path(temp) / "tokenize"
        subprocess.run(
            [
                "swiftc",
                "-F",
                framework,
                "-framework",
                "llama",
                "-Xlinker",
                "-rpath",
                "-Xlinker",
                framework,
                directory / "Tokenize.swift",
                "-o",
                executable,
            ],
            check=True,
        )
        examples = subprocess.check_output([sys.executable, directory / "examples.py"])
        data = subprocess.check_output([executable, path], input=examples)
        return [json.loads(line) for line in data.splitlines()]


rank = 8
scale = 4.0
start = 15


def export(path, adapters):
    out = gguf.GGUFWriter(path, "qwen35")
    out.add_type("adapter")
    out.add_string("adapter.type", "lora")
    out.add_float32("adapter.lora.alpha", rank * scale)
    out.add_name("Veil Thread Summaries Qwen3.5 0.8B")
    for name, adapter in adapters.items():
        for side in ("a", "b"):
            arr = getattr(adapter, "lora_" + side)
            out.add_tensor(name + ".lora_" + side, np.asarray(arr.T.astype(mx.float16)).copy())
    out.write_header_to_file()
    out.write_kv_data_to_file()
    out.write_tensors_to_file()
    out.close()


def pad(x, n):
    return x + [0] * (n - len(x))


def layer_forward(layer, h):
    if not layer.is_linear:
        return layer(h, mask="causal")
    # Freeze recurrent attention, retaining the residual gradient without storing its state history.
    h = h + mx.stop_gradient(layer.linear_attn(layer.input_layernorm(h)))
    return h + layer.mlp(layer.post_attention_layernorm(h))


def loss(model, h, offsets, targets, mask):
    for layer in model.layers[start:]:
        h = layer_forward(layer, h)
    selected = h[mx.arange(h.shape[0])[:, None], offsets]
    logits = model.embed_tokens.as_linear(model.norm(selected))
    ce = nn.losses.cross_entropy(logits.astype(mx.float32), targets)
    return (ce * mask).sum() / mask.sum()


def train(path, output):
    with path.open("rb") as f:
        if (
            hashlib.file_digest(f, "sha256").hexdigest()
            != "bd258782e35f7f458f8aced1adc053e6e92e89bc735ba3be89d38a06121dc517"
        ):
            raise ValueError("Expected the Q4_K_M weights pinned in SummaryModel.swift")
    if output.exists():
        raise FileExistsError(output)
    rows = samples(path)
    mx.random.seed(12)
    model = load(path).model
    rng = np.random.default_rng(23)
    adapters = {}
    for i, layer in enumerate(model.layers):
        if i < start:
            continue
        if layer.is_linear:
            continue
        for k in ["attn_q", "attn_v", "attn_output", "ffn_down", "ffn_gate", "ffn_up"]:
            module, attr = names[k].split(".")
            target = getattr(layer, module)
            adapter = LoRALinear.from_base(getattr(target, attr), r=rank, scale=scale)
            setattr(target, attr, adapter)
            adapters[f"blk.{i}.{k}.weight"] = adapter
    length = max(len(x + y) for x, y in rows)
    answers = max(len(y) for x, y in rows)
    # Cache the frozen prefix once. Only full attention blocks 15, 19 and 23 have LoRA weights.
    chunks = []
    for k in range(0, len(rows), 8):
        inp = mx.array([pad(x + y, length) for x, y in rows[k : k + 8]])
        h = model.embed_tokens(inp)
        for layer in model.layers[:start]:
            h = layer_forward(layer, h)
        mx.eval(h)
        chunks.append(h)
    cache = mx.concatenate(chunks)
    step_fn = nn.value_and_grad(model, loss)
    opt = optim.AdamW(learning_rate=0.0001, bias_correction=True)
    for step, ids in enumerate(rng.permutation(len(rows)).reshape(-1, 4)[:100], 1):
        batch = [rows[j] for j in ids]
        offsets = mx.array([pad(list(range(len(x) - 1, len(x) + len(y) - 1)), answers) for x, y in batch])
        targets = mx.array([pad(y, answers) for _, y in batch])
        mask = mx.array([pad([1] * len(y), answers) for _, y in batch])
        value, grads = step_fn(model, cache[mx.array(ids)], offsets, targets, mask)
        opt.update(model, grads)
        mx.eval(value, model.trainable_parameters(), opt.state)
        if step % 10 == 0:
            print(step, value.item(), flush=True)
    export(output, adapters)


if __name__ == "__main__":
    if len(sys.argv) != 3:
        raise SystemExit(__doc__)
    train(Path(sys.argv[1]), Path(sys.argv[2]))
