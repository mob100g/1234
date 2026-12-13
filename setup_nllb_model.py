#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Prepare NLLB-200 distilled 1.3B for AutoTranslateLocal v3.0.
Downloads the public Hugging Face model and converts it to CTranslate2 INT8.
"""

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


def main():
    print("=" * 72)
    print(" AutoTranslateLocal v3.0 - NLLB model setup")
    print(" Model: " + MODEL_ID)
    print(" Output: " + str(DEST))
    print("=" * 72)

    # Keep an already-installed CTranslate2 build (including its CUDA support).
    if importlib.util.find_spec("ctranslate2") is None:
        pip_install("ctranslate2>=4.4,<5")

    if importlib.util.find_spec("sentencepiece") is None:
        pip_install("sentencepiece>=0.1.99")

    if importlib.util.find_spec("transformers") is None:
        pip_install("transformers>=4.40,<5")

    if importlib.util.find_spec("torch") is None:
        print("\nPyTorch is needed only for model conversion. Installing its CPU build.")
        pip_install("torch", extra_args=["--index-url", "https://download.pytorch.org/whl/cpu"])

    import ctranslate2
    import sentencepiece as spm

    version = tuple(int(part) for part in ctranslate2.__version__.split(".")[:2] if part.isdigit())
    if version and version < (4, 4):
        print("CTranslate2 4.4 or newer is required for this setup.")
        pip_install("ctranslate2>=4.4,<5")

    converter = find_converter()
    if not converter:
        print("CTranslate2 converter command was not found. Updating CTranslate2 tools.")
        pip_install("ctranslate2>=4.4,<5")
        converter = find_converter()
    if not converter:
        raise RuntimeError("ct2-transformers-converter is still unavailable.")

    if DEST.exists() and not (DEST / "model.bin").exists():
        print("Removing an incomplete previous conversion folder.")
        shutil.rmtree(DEST)

    if not (DEST / "model.bin").exists():
        cmd = [
            converter,
            "--model", MODEL_ID,
            "--output_dir", str(DEST),
            "--quantization", "int8",
            "--copy_files", "sentencepiece.bpe.model",
        ]
        run(cmd)

    spm_path = DEST / "sentencepiece.bpe.model"
    if not spm_path.exists():
        print("Tokenizer file was not copied by the converter; downloading it separately.")
        from huggingface_hub import hf_hub_download
        downloaded = hf_hub_download(repo_id=MODEL_ID, filename="sentencepiece.bpe.model")
        shutil.copy2(downloaded, spm_path)

    if not (DEST / "model.bin").exists() or not spm_path.exists():
        raise RuntimeError("Conversion did not produce the required model and tokenizer files.")

    print("\nChecking the converted model with a short English-to-Hebrew test...")
    processor = spm.SentencePieceProcessor(model_file=str(spm_path))
    translator = ctranslate2.Translator(str(DEST), device="cpu", compute_type="int8")
    source = ["eng_Latn"] + processor.encode("Hello, how are you?", out_type=str) + ["</s>"]
    result = translator.translate_batch(
        [source], target_prefix=[["heb_Hebr"]], beam_size=2, max_decoding_length=64
    )[0].hypotheses[0]
    if result and result[0] == "heb_Hebr":
        result = result[1:]
    if "</s>" in result:
        result = result[:result.index("</s>")]
    probe = processor.decode(result).strip()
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
