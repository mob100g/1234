#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Prepare NLLB-200 distilled 1.3B for AutoTranslateLocal v3.0.
Downloads the model, converts it to CTranslate2 INT8, and saves the official
Hugging Face tokenizer beside the converted weights.
"""

import importlib.metadata
import importlib.util
import os
import shutil
import subprocess
import sys
from pathlib import Path

MODEL_ID = "facebook/nllb-200-distilled-1.3B"
ROOT = Path(__file__).resolve().parent
DEST = ROOT / "nllb-200-distilled-1.3B-ct2"


def run(args):
    print("\n>", " ".join(str(x) for x in args), flush=True)
    subprocess.check_call([str(x) for x in args])


def pip_install(*packages, extra_args=None):
    cmd = [sys.executable, "-m", "pip", "install"]
    if extra_args:
        cmd.extend(extra_args)
    cmd.extend(packages)
    run(cmd)


def find_converter():
    found = shutil.which("ct2-transformers-converter")
    if found:
        return found
    scripts = Path(sys.executable).parent / "Scripts"
    for name in ("ct2-transformers-converter.exe", "ct2-transformers-converter"):
        candidate = scripts / name
        if candidate.exists():
            return str(candidate)
    return None


def ensure_package(module_name, requirement, import_name=None):
    if importlib.util.find_spec(module_name) is None:
        pip_install(requirement)


def main():
    print("=" * 72)
    print(" AutoTranslateLocal v3.0 - NLLB model setup")
    print(" Model: " + MODEL_ID)
    print(" Output: " + str(DEST))
    print("=" * 72)

    ensure_package("ctranslate2", "ctranslate2>=4.4,<5")
    ensure_package("sentencepiece", "sentencepiece>=0.1.99")
    ensure_package("transformers", "transformers>=4.40,<5")
    if importlib.util.find_spec("torch") is None:
        print("\\nPyTorch is needed only for model conversion. Installing its CPU build.")
        pip_install("torch", extra_args=["--index-url", "https://download.pytorch.org/whl/cpu"])

    # Upgrade only when the installed CTranslate2 is too old for this converter.
    try:
        version_text = importlib.metadata.version("ctranslate2")
        version = tuple(int(part) for part in version_text.split(".")[:2])
    except Exception:
        version = (0, 0)
    if version < (4, 4):
        pip_install("ctranslate2>=4.4,<5")
        print("CTranslate2 was upgraded. Restarting setup to reload the new version.")
        os.execv(sys.executable, [sys.executable] + sys.argv)

    converter = find_converter()
    if not converter:
        raise RuntimeError("ct2-transformers-converter was not installed with CTranslate2.")

    if DEST.exists() and not (DEST / "model.bin").exists():
        print("Removing an incomplete previous conversion folder.")
        shutil.rmtree(DEST)

    if not (DEST / "model.bin").exists():
        run([
            converter,
            "--model", MODEL_ID,
            "--output_dir", str(DEST),
            "--quantization", "int8",
        ])

    print("\nSaving the official NLLB tokenizer locally...")
    from transformers import AutoTokenizer
    tokenizer = AutoTokenizer.from_pretrained(
        MODEL_ID, src_lang="eng_Latn", tgt_lang="heb_Hebr")
    tokenizer.save_pretrained(DEST)

    if not (DEST / "model.bin").exists():
        raise RuntimeError("Conversion did not produce model.bin.")
    if not (DEST / "tokenizer_config.json").exists():
        raise RuntimeError("The NLLB tokenizer configuration was not saved.")

    print("\nChecking the converted model with a short English-to-Hebrew test...")
    import ctranslate2
    tokenizer = AutoTokenizer.from_pretrained(
        DEST, src_lang="eng_Latn", tgt_lang="heb_Hebr", local_files_only=True)
    translator = ctranslate2.Translator(str(DEST), device="cpu", compute_type="int8")
    source = tokenizer.convert_ids_to_tokens(
        tokenizer.encode("Hello, how are you?", add_special_tokens=True))
    result = translator.translate_batch(
        [source], target_prefix=[["heb_Hebr"]],
        beam_size=2, max_decoding_length=64
    )[0].hypotheses[0]
    target_tokens = list(result)
    if target_tokens and target_tokens[0] == "heb_Hebr":
        target_tokens = target_tokens[1:]
    target_ids = tokenizer.convert_tokens_to_ids(target_tokens)
    probe = tokenizer.decode(
        target_ids, skip_special_tokens=True,
        clean_up_tokenization_spaces=True).strip()
    if not probe:
        raise RuntimeError("The converted model loaded but returned an empty test translation.")

    print("\nSetup completed successfully.")
    print("Test translation: " + probe)
    print("Model folder: " + str(DEST))
    print("You can now run AutoTranslateLocal.bat.")
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except Exception as exc:
        print("\n[ERROR] " + str(exc), file=sys.stderr)
        print("Check your internet connection, available disk space, and Python 3.11 installation.")
        raise
