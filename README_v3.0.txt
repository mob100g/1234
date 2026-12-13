AutoTranslateLocal v3.0 - NLLB Quality Engine
==============================================

FILES
-----
local_translate.py
    Translation engine. NLLB-200 distilled 1.3B is the default.
    Legacy OPUS-MT remains supported in manifests using model_type="opus".

AutoTranslateLocal.ps1
    Main video/subtitle workflow. Keeps the existing ASS/SRT extraction,
    sign handling, cleaning, MKV muxing, SRT export, dictionaries and reports.

AutoTranslateLocal.bat
    Starts the PowerShell workflow.

setup_nllb_model.py / setup_nllb_model.bat
    One-time NLLB download and CTranslate2 INT8 conversion.

FIRST SETUP
-----------
1. Keep all files in the same AutoTranslateLocal folder.
2. Run setup_nllb_model.bat once.
3. The first setup downloads the NLLB model (about 5.5 GB) and converts it.
4. After the test translation succeeds, run AutoTranslateLocal.bat.

HARDWARE NOTES
--------------
The model is converted to INT8. CTranslate2 documents INT8/INT8-FP32 support
for NVIDIA compute capability 6.1, which includes the GTX 1060 generation.
The PowerShell workflow uses a conservative token batch size of 512 for
6 GB GPUs. If CUDA still runs out of memory, set device to "cpu" in the
settings block of AutoTranslateLocal.ps1; it will be slower but should use
system RAM instead.

QUALITY / VALIDATION
--------------------
This is a quality-focused model change, not a claim that every subtitle will
be better. NLLB is a large multilingual translation model; slang, jokes,
anime-specific phrasing and Hebrew naturalness still need comparison on real
episodes. Keep the existing OPUS folder as a fallback until you compare
representative scenes and review the Reports/*_suspects.txt output.

LICENSE
-------
The facebook/nllb-200-distilled-1.3B model is published under
CC-BY-NC-4.0 (Creative Commons Attribution-NonCommercial 4.0).
Use it only in ways allowed by that license. The AutoTranslateLocal scripts
and the NLLB model have separate licenses.

The original main branch is not changed. This v3.0 update is on a separate
GitHub branch named v3.0-nllb-quality.
