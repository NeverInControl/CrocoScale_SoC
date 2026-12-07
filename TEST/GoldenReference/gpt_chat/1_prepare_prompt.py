#!/usr/bin/env python3
"""
CrocoScale SoC — Pretrained LLM Prompt Preprocessor (1_prepare_prompt.py)

Tokenizes any user question using the pretrained Veyra2-Mango-15M-Instruct
digit-aware ByteLevel BPE vocabulary (8,192 tokens) and formats it with the
model's ChatML conversation template, writing prompt_tokens.json for Step 2.

Usage:
  python3 TEST/GoldenReference/gpt_chat/1_prepare_prompt.py
  python3 TEST/GoldenReference/gpt_chat/1_prepare_prompt.py --prompt "Give me 3 short tips for learning programming."
  python3 TEST/GoldenReference/gpt_chat/1_prepare_prompt.py --prompt "How can I stay healthy and productive every day?" --max-new-tokens 28
"""

import argparse
import json
import os
import re
import urllib.request

HF_REPO = "veyra-ai/Veyra2-Mango-15M-Instruct"
DEFAULT_SYSTEM_PROMPT = (
    "## Metadata\n\nKnowledge Cutoff Date: Early 2025\n\n"
    "## Custom Instructions\n\n"
    "You are Veyra2-Mango-15M-Instruct, a helpful AI assistant made by Veyra AI."
)
DEFAULT_USER_PROMPT = "Hello! Who are you and how can you help me?"


def ensure_model_file(model_dir: str, filename: str) -> str:
    os.makedirs(model_dir, exist_ok=True)
    dst = os.path.join(model_dir, filename)
    if os.path.isfile(dst) and os.path.getsize(dst) > 0:
        return dst
    url = f"https://huggingface.co/{HF_REPO}/resolve/main/{filename}"
    print(f"  [DOWNLOAD] Fetching {filename} from HuggingFace ({HF_REPO})...")
    req = urllib.request.Request(url, headers={"User-Agent": "Mozilla/5.0"})
    with urllib.request.urlopen(req, timeout=180) as resp, open(dst, "wb") as f:
        while True:
            chunk = resp.read(1024 * 1024)
            if not chunk:
                break
            f.write(chunk)
    return dst


def bytes_to_unicode() -> dict:
    bs = (
        list(range(ord("!"), ord("~") + 1))
        + list(range(ord("¡"), ord("¬") + 1))
        + list(range(ord("®"), ord("ÿ") + 1))
    )
    cs = bs[:]
    extra = 0
    for b in range(256):
        if b not in bs:
            bs.append(b)
            cs.append(256 + extra)
            extra += 1
    return dict(zip(bs, [chr(n) for n in cs]))


class PureBPETokenizer:
    """Zero-dependency ByteLevel + individual-digit BPE tokenizer matching tokenizer.json."""

    def __init__(self, tok_json_path: str):
        with open(tok_json_path, "r", encoding="utf-8") as f:
            tj = json.load(f)
        self.vocab = tj["model"]["vocab"]
        self.id_to_tok = {v: k for k, v in self.vocab.items()}
        self.added = {}
        for entry in tj.get("added_tokens", []):
            self.added[entry["content"]] = entry["id"]
            self.id_to_tok[entry["id"]] = entry["content"]

        self.ranks = {}
        for rank, merge in enumerate(tj["model"]["merges"]):
            pair = (merge[0], merge[1]) if isinstance(merge, list) else tuple(merge.split(" ", 1))
            self.ranks[pair] = rank

        self.b2u = bytes_to_unicode()
        self.u2b = {v: k for k, v in self.b2u.items()}
        self.word_pat = re.compile(
            r"""'s|'t|'re|'ve|'m|'ll|'d| ?[A-Za-z]+| ?[0-9]| ?[^\sA-Za-z0-9]+|\s+(?!\S)|\s+"""
        )

    def _bpe(self, symbols: list) -> list:
        syms = list(symbols)
        while len(syms) > 1:
            best_pair = None
            best_rank = 10**12
            for idx in range(len(syms) - 1):
                pair = (syms[idx], syms[idx + 1])
                r = self.ranks.get(pair, 10**12)
                if r < best_rank:
                    best_rank = r
                    best_pair = pair
            if best_pair is None:
                break
            merged = []
            idx = 0
            while idx < len(syms):
                if idx < len(syms) - 1 and (syms[idx], syms[idx + 1]) == best_pair:
                    merged.append(syms[idx] + syms[idx + 1])
                    idx += 2
                else:
                    merged.append(syms[idx])
                    idx += 1
            syms = merged
        return syms

    def encode(self, text: str) -> list:
        specials = sorted(self.added.keys(), key=len, reverse=True)
        segments = [text]
        for sp in specials:
            next_segs = []
            for seg in segments:
                if seg in self.added:
                    next_segs.append(seg)
                else:
                    parts = seg.split(sp)
                    for p_idx, part in enumerate(parts):
                        if part:
                            next_segs.append(part)
                        if p_idx < len(parts) - 1:
                            next_segs.append(sp)
            segments = next_segs

        ids = []
        for seg in segments:
            if seg in self.added:
                ids.append(self.added[seg])
                continue
            for piece in self.word_pat.findall(seg):
                mapped = [self.b2u[b] for b in piece.encode("utf-8")]
                for sub in self._bpe(mapped):
                    ids.append(self.vocab[sub])
        return ids

    def decode(self, ids: list, skip_special: bool = True) -> str:
        special_ids = set(self.added.values())
        buf = bytearray()
        parts = []
        for tid in ids:
            tid = int(tid)
            if tid in special_ids:
                if not skip_special:
                    if buf:
                        parts.append(buf.decode("utf-8", errors="replace"))
                        buf.clear()
                    parts.append(self.id_to_tok[tid])
                continue
            tok = self.id_to_tok.get(tid, "")
            for ch in tok:
                if ch in self.u2b:
                    buf.append(self.u2b[ch])
        if buf:
            parts.append(buf.decode("utf-8", errors="replace"))
        return "".join(parts)

    def token_ascii_piece(self, tid: int, max_bytes: int = 32) -> bytes:
        """Returns printable ASCII representation of a single token ID for RTL console streaming."""
        special_ids = set(self.added.values())
        if tid in special_ids:
            raw = self.id_to_tok[tid]
        else:
            tok = self.id_to_tok.get(tid, "")
            b_raw = bytearray(self.u2b[ch] for ch in tok if ch in self.u2b)
            raw = b_raw.decode("utf-8", errors="replace")
        clean_chars = []
        for ch in raw:
            code = ord(ch)
            if ch in ("\n", "\t") or (32 <= code <= 126):
                clean_chars.append(ch)
        encoded = "".join(clean_chars).encode("ascii", errors="ignore")[:max_bytes]
        return encoded.ljust(max_bytes, b"\x00")


def format_chatml(user_prompt: str, custom_system: str = "") -> str:
    sys_body = DEFAULT_SYSTEM_PROMPT
    if custom_system.strip():
        sys_body = f"{sys_body}\n\n{custom_system.strip()}"
    return (
        f"<|im_start|>system\n{sys_body}<|im_end|>\n"
        f"<|im_start|>user\n{user_prompt.strip()}<|im_end|>\n"
        f"<|im_start|>assistant\n"
    )


def main():
    parser = argparse.ArgumentParser(description="Prepare tokenized ChatML prompt for CrocoScale Pretrained LLM Demo.")
    parser.add_argument("--prompt", type=str, default=DEFAULT_USER_PROMPT, help="User question / chat message.")
    parser.add_argument("--system", type=str, default="", help="Optional extra system instruction.")
    parser.add_argument("--max-new-tokens", type=int, default=24, help="Maximum assistant reply tokens to generate.")
    args = parser.parse_args()

    script_dir = os.path.dirname(os.path.abspath(__file__))
    model_dir = os.path.join(script_dir, "model")
    tok_path = ensure_model_file(model_dir, "tokenizer.json")
    tokenizer = PureBPETokenizer(tok_path)

    formatted = format_chatml(args.prompt, args.system)
    prompt_ids = tokenizer.encode(formatted)
    if len(prompt_ids) + args.max_new_tokens > 192:
        raise ValueError(
            f"Prompt ({len(prompt_ids)} tokens) + max_new_tokens ({args.max_new_tokens}) exceeds MAX_SEQ=192."
        )

    out_json = os.path.join(script_dir, "prompt_tokens.json")
    payload = {
        "model_repo": HF_REPO,
        "user_prompt": args.prompt.strip(),
        "custom_system": args.system.strip(),
        "formatted_chatml": formatted,
        "prompt_ids": prompt_ids,
        "max_new_tokens": int(args.max_new_tokens),
    }
    with open(out_json, "w", encoding="utf-8") as f:
        json.dump(payload, f, indent=2)

    print("=======================================================================")
    print(" >>> CrocoScale SoC: ChatML Prompt Prepared (1_prepare_prompt.py) <<<")
    print("=======================================================================")
    print(f"  User Prompt    : {args.prompt.strip()}")
    print(f"  Prompt Tokens  : {len(prompt_ids)} BPE tokens")
    print(f"  Max New Tokens : {args.max_new_tokens}")
    print(f"  Saved Payload  : {out_json}")


if __name__ == "__main__":
    main()
