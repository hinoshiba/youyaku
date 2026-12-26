"""Exercise the shipping engine on CPU with synthetic GGUFs and the pinned library."""
import os
from pathlib import Path
from struct import pack
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parent.parent


def u32(value):
    return pack("<I", value)


def u64(value):
    return pack("<Q", value)


def string(text):
    raw = text.encode()
    return u64(len(raw)) + raw


def array(kind, values):
    encode = {5: lambda v: pack("<i", v), 6: lambda v: pack("<f", v), 8: string}[kind]
    return u32(kind) + u64(len(values)) + b"".join(map(encode, values))


def align(data):
    return data + bytes(-len(data) % 32)


def write_model(path, piece, split=None, template=None):
    """One layer with zero attention and feed-forward weights. No trained data."""
    width = 32
    vocab = ["<unk>", "<s>", "</s>"] + [f"<0x{v:02X}>" for v in range(256)] + ["▁", piece]
    count = len(vocab)
    metadata = {
        "general.architecture": (8, string("llama")),
        "general.name": (8, string("synthetic-stream")),
        "general.file_type": (4, u32(0)),
        "llama.context_length": (4, u32(4096)),
        "llama.embedding_length": (4, u32(width)),
        "llama.block_count": (4, u32(1)),
        "llama.feed_forward_length": (4, u32(width)),
        "llama.attention.head_count": (4, u32(1)),
        "llama.attention.head_count_kv": (4, u32(1)),
        "llama.rope.dimension_count": (4, u32(width)),
        "llama.attention.layer_norm_rms_epsilon": (6, pack("<f", 1e-5)),
        "tokenizer.ggml.model": (8, string("llama")),
        "tokenizer.ggml.tokens": (9, array(8, vocab)),
        "tokenizer.ggml.scores": (9, array(6, [0] * count)),
        "tokenizer.ggml.token_type": (9, array(5, [2, 3, 3] + [6] * 256 + [1, 1])),
        "tokenizer.ggml.bos_token_id": (4, u32(1)),
        "tokenizer.ggml.eos_token_id": (4, u32(2)),
    }

    if template is not None:
        metadata["tokenizer.chat_template"] = (8, string(template))

    # Greedy sampling repeats a piece or a sequence of distinct byte tokens.
    # Each embedding selects the next output column.
    cycle = [3 + b for b in split] if split else [count - 1]
    assert len(cycle) == len(set(cycle)) <= width
    embeddings = [0.0] * (width * count)
    output = [0.0] * (width * count)
    for token in range(count):
        column = (cycle.index(token) + 1) % len(cycle) if token in cycle else 0
        embeddings[width * token + column] = 1.0
    for column, token in enumerate(cycle):
        output[width * token + column] = 1.0

    weights = {
        "token_embd.weight": ((width, count), embeddings),
        "output.weight": ((width, count), output),
        "output_norm.weight": ((width,), [1.0] * width),
    }
    for name in ("attn_norm", "ffn_norm"):
        weights[f"blk.0.{name}.weight"] = ((width,), [1.0] * width)
    for name in ("attn_q", "attn_k", "attn_v", "attn_output", "ffn_gate", "ffn_down", "ffn_up"):
        weights[f"blk.0.{name}.weight"] = ((width, width), [0.0] * (width * width))

    # GGUF v3 with float32 tensors aligned to 32-byte boundaries.
    header = b"GGUF" + u32(3) + u64(len(weights)) + u64(len(metadata))
    for key, (kind, value) in metadata.items():
        header += string(key) + u32(kind) + value
    data = b""
    for name, (dims, values) in weights.items():
        header += string(name) + u32(len(dims)) + b"".join(map(u64, dims)) + u32(0) + u64(len(data))
        data = align(data + pack(f"<{len(values)}f", *values))
    path.write_bytes(align(header) + data)


def main():
    framework = ROOT / "Vendor/build-apple/llama.xcframework/macos-arm64_x86_64"
    with tempfile.TemporaryDirectory() as directory:
        work = Path(directory)
        for size in (1, 511, 512, 513, 65536, 65537):
            write_model(work / f"{size}.gguf", "a" * size)
        write_model(work / "replacement.gguf", "b")
        write_model(work / "chatml.gguf", "a", template="chatml")
        write_model(work / "long.gguf", "き" * 181)
        write_model(work / "split.gguf", "unused", split="青".encode())
        write_model(work / "mixed.gguf", "unused", split="Aé青🍵".encode())
        write_model(work / "interrupted.gguf", "unused", split=b"\xc2" + "青".encode())
        binary = work / "test-llama"
        subprocess.run([
            "swiftc", "-F", framework, "-framework", "llama", "-Xlinker", "-rpath", "-Xlinker", framework,
            "Scripts/eval/Sources/eval/Shims.swift", "Sources/Youyaku/LLM/LlamaEngine.swift",
            "Scripts/TestLlamaEngine.swift", "-o", binary,
        ], cwd=ROOT, check=True)
        subprocess.run([binary, work], check=True, timeout=60,
                       env={**os.environ, "YOUYAKU_GPU_LAYERS": "0"})


if __name__ == "__main__":
    main()
