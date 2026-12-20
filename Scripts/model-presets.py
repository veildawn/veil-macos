#!/usr/bin/env python3
"""Build Veil's offline chat presets from a signed veildawn/ai-model-registry snapshot."""
import argparse
import base64
import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile

REPO = "veildawn/ai-model-registry"
PUBLIC_KEY = "7454620c5dac2bc6e9faee89b36de9b67c5779fcb3fde88183808454ea53b763"
ROOT = Path(__file__).resolve().parents[1]
OUTPUT = ROOT / "Packages/VeilHostKit/Sources/VeilProviders/Generated/ModelRegistry.swift"

LICENSE = """MIT License

Copyright (c) 2026 Veildawn

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE."""

# Pick the vendor's own row before a reseller for unqualified IDs. Keep the
# channel-specific data as well, including different limits on the same model.
PRIORITY = (
    "anthropic", "codex", "gemini", "xai", "deepseek", "glm", "kimi", "minimax",
    "mimo", "qianwen", "stepfun", "ark", "tokenhub", "sensenova", "doubao-work",
    "opencode-go", "vercel", "cline", "ollama", "vertex", "bedrock",
)
# Some gateways route specialist models through "chat" as well. They cannot
# supply a text conversation preset. Router aliases have no single model.
EXCLUDE = re.compile(
    r"(?:^|[-/])(?:audio|tts|asr|voice|video|image|images|embedding|embeddings|"
    r"rerank|transcribe|music|realtime|guard|safeguard|decision|nano-banana|"
    r"deep-research|computer-use|robotics|router)(?:$|[-/])|"
    r"^(?:auto$|stepaudio|big-pickle$|cat-jam-|crouton-|iceman-|space-bunny|"
    r"hungerg-|omen-|union-alpha$|beam(?:-|$))"
)


def download(url):
    return subprocess.check_output([
        "curl", "--proto", "=https", "-fsSL", "--retry", "2", "--max-time", "40",
        "--max-filesize", "8388608", url,
    ])


def verify(bundle, envelope):
    digest = hashlib.sha256(bundle).hexdigest()
    if (envelope["algorithm"] != "ed25519" or envelope["artifact"] != "all.json"
            or envelope["sha256"] != digest or envelope["key_id"] != "ed25519:" + PUBLIC_KEY[:16]):
        raise ValueError("invalid registry envelope or mismatched all.json digest")
    payload = f"all.json\n{digest}\n".encode()
    parts = (bytes.fromhex(PUBLIC_KEY), bytes.fromhex(envelope["sig"]), payload)
    subprocess.run(["swift", "-", *(base64.b64encode(p).decode() for p in parts)],
                   check=True, text=True, input="""
import CryptoKit
import Foundation
let bytes = CommandLine.arguments.dropFirst().compactMap { Data(base64Encoded: $0) }
guard bytes.count == 3, let key = try? Curve25519.Signing.PublicKey(rawRepresentation: bytes[0]),
      key.isValidSignature(bytes[1], for: bytes[2]) else {
    print("Invalid ai-model-registry signature")
    exit(1)
}
""")


def rows(bundle):
    files = bundle["files"]
    index = files["index.json"]
    if bundle["version"] != 1 or index["version"] != 1:
        raise ValueError("unsupported registry format")
    providers = index["providers"]
    order = [name for name in PRIORITY if name in providers] + sorted(set(providers) - set(PRIORITY))
    for provider in order:
        doc = files[f"providers/{provider}.json"]
        if doc["name"] != provider or not re.fullmatch(r"[a-z0-9-]+", provider):
            raise ValueError(f"invalid provider {provider}")
        for row in doc["models"]:
            model = row["model"].lower()
            if row.get("surface") != "chat" or EXCLUDE.search(model.split("/")[-1]):
                continue
            context, output = row.get("context_window"), row.get("output_ceiling")
            if context is None:
                continue
            if type(context) is not int or not 0 < context <= 100_000_000:
                raise ValueError(f"invalid context window for {provider}/{model}")
            if output is not None and (type(output) is not int or not 0 < output <= context):
                print(f"Skipping {provider}/{model}: output {output} outside 1...{context}", file=sys.stderr)
                continue
            image = "image" in row.get("input_modalities", [])
            levels = tuple(row.get("effort_levels", []))
            if any(level not in ("none", "instant", "minimal", "low", "medium", "high", "xhigh", "max")
                   for level in levels):
                raise ValueError(f"unrecognized effort level for {provider}/{model}")
            # Only the explicitly listed spellings are sold by this channel.
            for suffix in row.get("variants", {"suffixes": [""]})["suffixes"]:
                name = model + suffix
                if not re.fullmatch(r"[a-z0-9][a-z0-9._:@/-]{0,255}", name):
                    raise ValueError(f"invalid model ID {name}")
                yield provider, name, context, output, image, levels


def render(revision, bundle):
    groups = {}
    for provider, name, *facts in rows(bundle):
        groups.setdefault((provider, *facts), []).append(name)
    if not groups:
        raise ValueError("empty registry")
    lines = [
        "// Generated by Scripts/model-presets.py. Update with make update-model-presets.",
        f"// https://github.com/{REPO}/blob/{revision}/all.json",
        "/*", LICENSE, "*/",
        "",
        "extension CustomModelPreset {",
        "    static func registry(_ add: (String, [String], Int, Int?, Bool, [String]) -> Void) {",
    ]
    for (provider, context, output, image, levels), names in groups.items():
        args = f"{context}, {output or 'nil'}, {str(image).lower()}, {json.dumps(levels)}"
        # Group equal facts without changing precedence between providers.
        names.sort()
        for i in range(0, len(names), 4):
            ids = json.dumps(names[i:i + 4])
            lines.append(f'        add("{provider}", {ids}, {args})')
    return "\n".join(lines + ["    }", "}", ""])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true", help="reproduce the checked-in revision")
    args = parser.parse_args()
    if args.check:
        revision = re.search(r"/blob/([0-9a-f]{40})/all.json", OUTPUT.read_text()).group(1)
    else:
        revision = json.loads(download(f"https://api.github.com/repos/{REPO}/commits/main"))["sha"]
    if not re.fullmatch("[0-9a-f]{40}", revision):
        raise ValueError("invalid registry commit")
    url = f"https://raw.githubusercontent.com/{REPO}/{revision}/all.json"
    data, envelope = download(url), json.loads(download(url + ".sig"))
    verify(data, envelope)
    source = render(revision, json.loads(data))
    if args.check:
        if OUTPUT.read_text() != source:
            raise SystemExit("Model snapshot differs from the registry. Run make update-model-presets.")
    else:
        OUTPUT.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=OUTPUT.parent) as stage:
            target = Path(stage) / OUTPUT.name
            target.write_text(source)
            target.replace(OUTPUT)
    print(f"{REPO}@{revision[:12]} -> {OUTPUT.relative_to(ROOT)}")


if __name__ == "__main__":
    main()
