#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
local_translate.py (v3.0) - Quality-focused offline English -> Hebrew subtitle translation.
Default engine: CTranslate2 + NLLB-200 distilled 1.3B (eng_Latn -> heb_Hebr).
Legacy OPUS-MT remains supported by setting model_type="opus" in the manifest.
"""
import os
import sys
import re
import json
import time
import traceback
from collections import Counter
import sentencepiece as spm

try:
    import spacy
    _NLP = spacy.load('en_core_web_sm', disable=['parser', 'lemmatizer'])
except Exception:
    _NLP = None

os.environ.setdefault('TRANSFORMERS_OFFLINE', '1')
os.environ.setdefault('HF_HUB_OFFLINE', '1')
os.environ.setdefault('TOKENIZERS_PARALLELISM', 'false')

try:
    sys.stdout.reconfigure(encoding='utf-8')
    sys.stderr.reconfigure(encoding='utf-8')
except Exception:
    pass


def log(msg=''):
    print(msg, flush=True)


# ----------------------------------------------------------------------------------------------
# constants & dictionaries
# ----------------------------------------------------------------------------------------------
BULLET = '\u2022'
HEB = '\u05D0-\u05EA'

TERMINAL_RX = re.compile(r'[.!?]["\')\]]*\s*$')
ELLIPSIS_END_RX = re.compile(r'(?:\.\.\.|\u2026|-)\s*$')
ELLIPSIS_START_RX = re.compile(r'^\s*(?:\.\.\.|\u2026|-)\s*')
DASH_RX = re.compile(r'^\s*[-\u2013\u2014]\s*')
LABEL_RX = re.compile(r"^[A-Z][A-Z0-9 .'\-]{1,24}:\s+")
CREDIT_LABEL_RX = re.compile(r'\b(?:translator|timer|editor|quality control|final quality control|translation|subtitles|staff|cast|production|typesetting|proofreading)\s*:', re.I)
LEAD_SDH_RX = re.compile(r'^\s*[\[(][^\])]{1,40}[\])]\s*(?=\S)')
KEEP_SIGN_RX = re.compile(
    r'(?i)\d|later|\bago\b|chapter|episode|flashback|present day|morning|afternoon|evening|night|week|month|year|hour|minute')
ALLOWED_LATIN_RX = re.compile(
    r'^(?:TV|OK|DJ|VIP|MVP|DNA|FBI|CIA|ID|PC|AI|CD|DVD|SMS|GPS|USB|OP|ED|USA|UK|UN|EU|IQ|ATM|SS|SSS|[SABCDEF])$')

FOREIGN_LANGS = {
    'russian': '\u05E8\u05D5\u05E1\u05D9\u05EA',
    'japanese': '\u05D9\u05E4\u05E0\u05D9\u05EA',
    'french': '\u05E6\u05E8\u05E4\u05EA\u05D9\u05EA',
    'spanish': '\u05E1\u05E4\u05E8\u05D3\u05D9\u05EA',
    'german': '\u05D2\u05E8\u05DE\u05E0\u05D9\u05EA',
    'chinese': '\u05E1\u05D9\u05E0\u05D9\u05EA',
    'korean': '\u05E7\u05D5\u05E8\u05D9\u05D0\u05E0\u05D9\u05EA',
    'italian': '\u05D0\u05D9\u05D8\u05DC\u05E7\u05D9\u05EA',
    'arabic': '\u05E2\u05E8\u05D1\u05D9\u05EA',
    'latin': '\u05DC\u05D8\u05D9\u05E0\u05D9\u05EA',
}
FOREIGN_TAG_RX = re.compile(
    r'^\s*[\[(]\s*(?:in\s+|speaking\s+)?(' + '|'.join(FOREIGN_LANGS.keys()) + r')\s*[\])]\s*', re.I)

CONTRACTIONS = [
    (re.compile(r"\bgonna\b", re.I), "going to"),
    (re.compile(r"\bwanna\b", re.I), "want to"),
    (re.compile(r"\bgotta\b", re.I), "have to"),
    (re.compile(r"\bkinda\b", re.I), "kind of"),
    (re.compile(r"\bsorta\b", re.I), "sort of"),
    (re.compile(r"\blemme\b", re.I), "let me"),
    (re.compile(r"\bgimme\b", re.I), "give me"),
    (re.compile(r"\bdunno\b", re.I), "do not know"),
    # Keep ain't: its correct expansion depends on context (am/are/is/has not).
    (re.compile(r"^['’]course\b", re.I), "Of course"),
    (re.compile(r"\by'all\b", re.I), "you all"),
    (re.compile(r"\bc'mon\b", re.I), "come on"),
    (re.compile(r"\b'cause\b", re.I), "because"),
]

FEMALE_VERB_FIXES = [
    (re.compile(r'(?<!\S)\u05D0\u05E0\u05D9 \u05D4\u05D5\u05DC\u05DA(?!\S)'), '\u05D0\u05E0\u05D9 \u05D4\u05D5\u05DC\u05DB\u05EA'),
    (re.compile(r'(?<!\S)\u05D0\u05E0\u05D9 \u05D9\u05D5\u05D3\u05E2(?!\S)'), '\u05D0\u05E0\u05D9 \u05D9\u05D5\u05D3\u05E2\u05EA'),
    (re.compile(r'(?<!\S)\u05D0\u05E0\u05D9 \u05E8\u05D5\u05E6\u05D4(?!\S)'), '\u05D0\u05E0\u05D9 \u05E8\u05D5\u05E6\u05D4'),
    (re.compile(r'(?<!\S)\u05D0\u05E0\u05D9 \u05D7\u05D5\u05E9\u05D1(?!\S)'), '\u05D0\u05E0\u05D9 \u05D7\u05D5\u05E9\u05D1\u05EA'),
    (re.compile(r'(?<!\S)\u05D0\u05E0\u05D9 \u05DE\u05D1\u05D9\u05DF(?!\S)'), '\u05D0\u05E0\u05D9 \u05DE\u05D1\u05D9\u05E0\u05D4'),
    (re.compile(r'(?<!\S)\u05D0\u05E0\u05D9 \u05DE\u05E6\u05D8\u05E2\u05E8(?!\S)'), '\u05D0\u05E0\u05D9 \u05DE\u05E6\u05D8\u05E2\u05E8\u05EA'),
    (re.compile(r'(?<!\S)\u05D0\u05E0\u05D9 \u05DE\u05E4\u05D7\u05D3(?!\S)'), '\u05D0\u05E0\u05D9 \u05DE\u05E4\u05D7\u05D3\u05EA'),
    (re.compile(r'(?<!\S)\u05D0\u05E0\u05D9 \u05E9\u05DE\u05D7(?!\S)'), '\u05D0\u05E0\u05D9 \u05E9\u05DE\u05D7\u05D4'),
    (re.compile(r'(?<!\S)\u05D0\u05E0\u05D9 \u05E6\u05E8\u05D9\u05DA(?!\S)'), '\u05D0\u05E0\u05D9 \u05E6\u05E8\u05D9\u05DB\u05D4'),
    (re.compile(r'(?<!\S)\u05D0\u05E0\u05D9 \u05D9\u05DB\u05D5\u05DC(?!\S)'), '\u05D0\u05E0\u05D9 \u05D9\u05DB\u05D5\u05DC\u05D4'),
]

HONORIFICS = {
    'san': '\u05E1\u05D0\u05DF', 'kun': '\u05E7\u05D5\u05DF', 'chan': "\u05E6'\u05D0\u05DF",
    'sama': '\u05E1\u05D0\u05DE\u05D4', 'senpai': '\u05E1\u05E0\u05E4\u05D0\u05D9', 'sempai': '\u05E1\u05E0\u05E4\u05D0\u05D9',
    'sensei': '\u05E1\u05E0\u05E1\u05D0\u05D9', 'dono': '\u05D3\u05D5\u05E0\u05D5', 'kohai': '\u05E7\u05D5\u05D4\u05D0\u05D9',
}
HONORIFIC_RX = re.compile(r'(?i)(?<=[\u05D0-\u05EA])-(san|kun|chan|sama|senpai|sempai|sensei|dono|kohai)(?![A-Za-z])')

IGNORE_NAMES = set('''
I OK TV FBI CIA DNA ID PC AI VIP MVP USA UK EU UN
Mr Mrs Ms Dr Prof Sir Madam Lord Lady King Queen Prince Princess Captain Master Sensei
Monday Tuesday Wednesday Thursday Friday Saturday Sunday
January February March April May June July August September October November December
God Jesus Christmas Halloween Easter Heaven Hell Earth Russian Japanese English Chinese American European
Yes No Yeah Nah Hey Hi Hello Please Thanks Thank Sorry Excuse Wait Stop Look Listen Come Go Well Oh Ah Um Uh
Right Sure Maybe Really Seriously What Why How Who Where When Good Great Cool Way Bad Man Dude Guy Mom Dad Boy Girl Miss Boss Bro Late
Sign Title Default Dialogue Top Bottom Note Screen Text Caption
'''.split())

STOP_HE = {'\u05D4\u05D5\u05D0', '\u05D4\u05D9\u05D0', '\u05DB\u05D0\u05DF', '\u05D6\u05D4', '\u05E9\u05DC\u05D4', '\u05E9\u05DC\u05D5', '\u05E9\u05DE\u05D4', '\u05E9\u05DE\u05D5'}

DEFAULTS = dict(
    model_dir='nllb-200-distilled-1.3B-ct2',
    model_type='nllb',
    source_lang='eng_Latn',
    target_lang='heb_Hebr',
    device='auto',
    beam_size=5,
    no_repeat_ngram=4,
    batch_tokens=512,
    max_decoding_length=384,
    merge_sentences=True,
    merge_gap_ms=1000,
    merge_max_blocks=4,
    merge_max_chars=240,
    fix_caps=True,
    strip_labels=True,
    protect_names=True,
    auto_names=True,
    name_min_count=3,
    skip_signs_with_dialogue=True,
    sign_open='[',
    sign_close=']',
    idioms_file='',
    fixes_file='',
)
# ----------------------------------------------------------------------------------------------
# text cleaning, normalization & smart splitting
# ----------------------------------------------------------------------------------------------
def extract_foreign_tag(lines):
    """Detects leading [Russian] / (In Japanese) tags before stripping SDH brackets."""
    found_lang = None
    cleaned = []
    for idx, ln in enumerate(lines):
        if idx == 0 and not found_lang:
            m = FOREIGN_TAG_RX.match(ln)
            if m:
                found_lang = FOREIGN_LANGS.get(m.group(1).lower())
                ln = ln[m.end():].strip()
        cleaned.append(ln)
    return cleaned, found_lang


def normalize_english(s):
    """Expands contractions and removes stutters (W-What -> What) for better OPUS-MT accuracy."""
    # Remove repeated spoken starts: W-What, Th-That, Sh-Sharkity.
    s = re.sub(r'\b([A-Za-z]{1,3})-\1([A-Za-z]*)', lambda m: m.group(1) + m.group(2), s, flags=re.I)
    for rx, rep in CONTRACTIONS:
        s = rx.sub(rep, s)
    return s


def dedup_repeats(s):
    """Removes repeated identical phrases (ignoring [ ]) and keeps a single clean copy."""
    raw = re.sub(r'^\[\s*(.*?)\s*\]$', r'\1', s.strip())
    # Collapse consecutive identical multi-word phrases (3+ words) or repeated lines
    raw = re.sub(r'\b((?:\S+\s+){2,}\S+)(?:\s+\1)+\b', r'\1', raw, flags=re.I)
    raw = re.sub(r'\b(\S{4,})(?:\s+\1){2,}\b', r'\1', raw, flags=re.I)
    return raw.strip()

def clean_text(s, cfg):
    s = (s.replace('\u2019', "'").replace('\u2018', "'").replace('\u201c', '"').replace('\u201d', '"')
          .replace('\u00a0', ' '))
    s = re.sub(r'<[^>]{1,40}>', '', s)
    s = re.sub(r'\{[^}]*\}', '', s)
    s = s.replace('\u266a', ' ').replace('\u266b', ' ')
    if cfg.get('strip_labels', True):
        t = LABEL_RX.sub('', s)
        if t.strip():
            s = t
    t = LEAD_SDH_RX.sub('', s)
    if t.strip():
        s = t
    s = dedup_repeats(s)
    s = normalize_english(s)
    return re.sub(r'\s+', ' ', s).strip()



def split_units(cleaned_lines):
    """Lines of one block -> (list of text units, bullet flag)."""
    seen_norm = set()
    clean = []
    for l in cleaned_lines:
        if not l or not l.strip():
            continue
        t = l.strip()
        norm = re.sub(r'^\[|\]$', '', t).strip().lower()
        if norm in seen_norm:
            continue
        seen_norm.add(norm)
        clean.append(t)
    if not clean:
        return [], False

    dashed = [bool(DASH_RX.match(l)) for l in clean]
    if len(clean) >= 2 and sum(dashed) >= 2:
        return [DASH_RX.sub('', l, count=1).strip() for l in clean], True
    clean = [DASH_RX.sub('', l, count=1).strip() if d else l for l, d in zip(clean, dashed)]
    clean = [l for l in clean if l]
    if len(clean) == 2 and all(TERMINAL_RX.search(l) for l in clean):
        # Detect two-speaker Q&A without dashes (e.g., "Are you ready?" / "Yes.")
        if clean[0].endswith(('?', '!')) and clean[1][0].isupper() and len(clean[1].split()) <= 6:
            return clean, True
        return clean, False
    return [' '.join(clean)], False


def is_caps(s):
    letters = [c for c in s if c.isalpha()]
    return len(letters) >= 4 and not any(c.islower() for c in letters)


def fix_caps(s):
    if not is_caps(s):
        return s
    s = s.lower()
    s = re.sub(r"(^|[.!?\u2026]\s+|[\"'(\[]\s*)([a-z])", lambda m: m.group(1) + m.group(2).upper(), s)
    s = re.sub(r"\bi\b", "I", s)
    s = re.sub(r"\bI'(m|ll|ve|d)\b", lambda m: "I'" + m.group(1), s)
    return s


def join_texts(parts):
    out = []
    for i, p in enumerate(parts):
        p = p.strip()
        if i > 0:
            p = ELLIPSIS_START_RX.sub('', p)
        if i < len(parts) - 1:
            p = ELLIPSIS_END_RX.sub('', p)
        out.append(p.strip())
    return ' '.join(x for x in out if x)


HEB_CONJ = ('\u05D0\u05D1\u05DC', '\u05DB\u05D9', '\u05D0\u05D6', '\u05D0\u05DD', '\u05DB\u05E9', '\u05D5')


def split_he(text, weights):
    """Split a Hebrew sentence into len(weights) parts, preferring punctuation and conjunctions."""
    words = text.split()
    k = len(weights)
    n = len(words)
    if k == 1:
        return [text]
    if n < k:
        return None
    total = float(sum(weights)) or 1.0
    cuts = []
    acc = 0.0
    prev = 0
    for j in range(k - 1):
        acc += weights[j]
        target = int(round(n * acc / total))
        lo = max(prev + 1, target - 3)
        hi = min(n - (k - 1 - j), target + 3)
        best = None
        best_score = 999
        for c in range(lo, hi + 1):
            dist = abs(c - target)
            score = dist * 10
            if words[c - 1][-1:] in ',.;:!?\u2026':
                score -= 25
            elif words[c].startswith(HEB_CONJ) and len(words[c]) >= 3:
                score -= 12
            if score < best_score:
                best_score = score
                best = c
        cut = best if best is not None else min(max(target, prev + 1), n - (k - 1 - j))
        cuts.append(cut)
        prev = cut
    parts = []
    s = 0
    for c in cuts + [n]:
        parts.append(' '.join(words[s:c]))
        s = c
    return parts


# ----------------------------------------------------------------------------------------------
# glossary / idioms / fixes & name extraction
# ----------------------------------------------------------------------------------------------
def parse_pairs(text):
    """'English=(tag) Hebrew' entries separated by newline , ; |   ('#' lines are comments, '*' = locked)."""
    entries = {}
    gender_rx = re.compile(r'\((\u05D6\u05DB\u05E8|\u05E0\u05E7\u05D1\u05D4)\)')
    for part in re.split(r'[,;|\r\n]+', text):
        t = part.strip()
        if not t or t.startswith('#'):
            continue
        locked = t.startswith('*')
        t = re.sub(r'^[-*\u2022\s]+', '', t)
        m = re.match(r'^([^=]+?)\s*=\s*(?:\(([^)]*)\)\s*)?(.+)$', t)
        if not m:
            continue
        en, tag, he = m.group(1).strip(), (m.group(2) or '').strip(), m.group(3).strip()
        if len(en) < 2 or not he:
            continue
        gender = 'F' if tag == '\u05E0\u05E7\u05D1\u05D4' else ('M' if tag == '\u05D6\u05DB\u05E8' else '')
        entries[en.lower()] = {'en': en, 'he': he, 'locked': locked, 'gender': gender}
    return entries

def read_pairs_file(path):
    if not path or not os.path.isfile(path):
        return {}
    try:
        with open(path, encoding='utf-8-sig') as f:
            return parse_pairs(f.read())
    except Exception as e:
        log('  [!] could not read %s: %s' % (path, e))
        return {}


def read_glossary(paths):
    merged = {}
    for p in paths:
        for k, v in read_pairs_file(p).items():
            if k in merged and merged[k]['locked'] and not v['locked']:
                continue
            merged[k] = v
    return {k: v for k, v in merged.items() if not re.search(r'[A-Za-z]', v['he'])}


def append_pairs(path, new_entries):
    if not path or not new_entries:
        return
    try:
        d = os.path.dirname(path)
        if d:
            os.makedirs(d, exist_ok=True)
        existing = read_pairs_file(path)
        lines = ['%s=%s' % (en, he) for en, he in new_entries.items() if en.lower() not in existing]
        if not lines:
            return
        prefix = ''
        if os.path.isfile(path):
            with open(path, 'rb') as f:
                raw = f.read()
            if raw and not raw.endswith(b'\n'):
                prefix = '\r\n'
        with open(path, 'a', encoding='utf-8', newline='') as f:
            f.write(prefix + '\r\n'.join(lines) + '\r\n')
    except Exception as e:
        log('  [!] could not write %s: %s' % (path, e))


def load_fixes(path):
    out = []
    for v in read_pairs_file(path).values():
        wrong, right = v['en'], v['he']
        if re.search(r'[\u05D0-\u05EA]', wrong):
            rx = re.compile(r'(?<![\u05D0-\u05EA])' + re.escape(wrong) + r'(?![\u05D0-\u05EA])')
        else:
            rx = re.compile(re.escape(wrong))
        out.append((rx, right))
    return out


_TR_DIG = [('tch', "\u05E6'"), ('sch', '\u05E9'), ('sh', '\u05E9'), ('ch', "\u05E6'"), ('th', '\u05EA'),
           ('ph', '\u05E4'), ('kh', '\u05D7'), ('ck', '\u05E7'), ('qu', '\u05E7\u05D5'), ('ng', '\u05E0\u05D2'),
           ('gh', ''), ('ee', '\u05D9'), ('ea', '\u05D9'), ('oo', '\u05D5'), ('ou', '\u05D0\u05D5'),
           ('ow', '\u05D0\u05D5'), ('ai', '\u05D9\u05D9'), ('ay', '\u05D9\u05D9'), ('ei', '\u05D9\u05D9'),
           ('ey', '\u05D9\u05D9'), ('ie', '\u05D9'), ('oa', '\u05D5'), ('au', '\u05D0\u05D5'), ('aw', '\u05D0\u05D5')]
_TR_ONE = {'b': '\u05D1', 'c': '\u05E7', 'd': '\u05D3', 'f': '\u05E4', 'g': '\u05D2', 'h': '\u05D4',
           'j': "\u05D2'", 'k': '\u05E7', 'l': '\u05DC', 'm': '\u05DE', 'n': '\u05E0', 'p': '\u05E4',
           'q': '\u05E7', 'r': '\u05E8', 's': '\u05E1', 't': '\u05D8', 'v': '\u05D5', 'w': '\u05D5',
           'x': '\u05E7\u05E1', 'y': '\u05D9', 'z': '\u05D6'}
_FINALS = {'\u05DB': '\u05DA', '\u05DE': '\u05DD', '\u05E0': '\u05DF', '\u05E4': '\u05E3', '\u05E6': '\u05E5'}


def translit(name):
    """Rule-based English -> Hebrew transliteration; preserves multi-word names."""
    # Transliterate each name component separately so surnames and compound names
    # do not collapse into one unreadable Hebrew token.
    if re.search(r'\s', name.strip()):
        return ' '.join(translit(part) for part in re.split(r'\s+', name.strip()) if part)
    s = re.sub(r'[^a-z]', '', name.lower())
    out = []
    i = 0
    n = len(s)
    while i < n:
        for d, h in _TR_DIG:
            if s.startswith(d, i):
                out.append(h)
                i += len(d)
                break
        else:
            c = s[i]
            nxt = s[i + 1] if i + 1 < n else ''
            if c in 'aeiou':
                if i == 0:
                    out.append({'a': '\u05D0', 'e': '\u05D0', 'i': '\u05D0\u05D9', 'o': '\u05D0\u05D5', 'u': '\u05D0\u05D5'}[c])
                elif c == 'i':
                    out.append('\u05D9')
                elif c in 'ou':
                    out.append('\u05D5')
                elif c == 'a' and i == n - 1:
                    out.append('\u05D4')
            elif c == 'c' and nxt in ('e', 'i', 'y'):
                out.append('\u05E1')
            elif c == 'g' and nxt in ('e', 'i', 'y'):
                out.append("\u05D2'")
            else:
                out.append(_TR_ONE.get(c, ''))
            i += 1
    word = ''.join(out)
    if not word:
        return name
    if word[-1] in _FINALS:
        word = word[:-1] + _FINALS[word[-1]]
    return word


def _skeleton(he):
    return re.sub(r"[\u05D0\u05D4\u05D5\u05D9'\u05F3]", '', he)


def _valid_person_name(value):
    """Conservative validation for a person name or ASS speaker label."""
    value = re.sub(r"\s+", " ", (value or "").strip())
    if not value or len(value) > 48:
        return False
    parts = value.split()
    if not 1 <= len(parts) <= 4:
        return False
    # Allow common apostrophe/hyphen forms, but require every component to look
    # like a proper-name token. This avoids treating arbitrary ASS style labels
    # or sentence fragments as character names.
    if not all(re.fullmatch(r"[A-Z][a-z]{1,19}(?:['’-][A-Z]?[a-z]{1,19})?", part) for part in parts):
        return False
    return not any(part in IGNORE_NAMES for part in parts)


def guess_hebrew_names(names, engine):
    """Use OPUS-MT as a spelling hint; validate it against conservative transliteration."""
    import difflib
    frames = ['The name is %s.' % n for n in names]
    outs = engine.translate(frames)
    res = {}
    for n, o in zip(names, outs):
        rule = translit(n)
        words = re.findall(r"[\u05D0-\u05EA'\u05F3]+", o or '')
        count = len(n.split())
        cand_words = words[-count:] if len(words) >= count else words
        cand = ' '.join(w.strip("'") for w in cand_words).strip()
        valid_words = cand.split()
        ok = (len(valid_words) == count and all(re.fullmatch(r"[\u05D0-\u05EA']{2,16}", w) and w not in STOP_HE for w in valid_words))
        if ok:
            a, b = _skeleton(cand.replace(' ', '')), _skeleton(rule.replace(' ', ''))
            ok = bool(a) and bool(b) and difflib.SequenceMatcher(None, a, b).ratio() >= 0.5
        res[n] = cand if ok else rule
    return res


def detect_names(texts, blocks, glossary, min_count):
    """Detect likely people only; do not mistake places/companies for characters."""
    found = {}

    def add(candidate):
        candidate = re.sub(r"\s+", " ", (candidate or "").strip())
        key = candidate.lower()
        if key and key not in glossary and _valid_person_name(candidate):
            found[key] = candidate

    # 1. ASS Actor/Name fields are the strongest available speaker evidence.
    for b in blocks:
        add(getattr(b, 'actor', ''))

    # 2. spaCy PERSON entities only. GPE/LOC/ORG are intentionally excluded:
    # they are often places or organizations mentioned in dialogue, not speakers.
    if _NLP is not None:
        for doc in _NLP.pipe(texts, batch_size=64):
            for ent in doc.ents:
                if ent.label_ == 'PERSON':
                    add(ent.text)

    # 3. Conservative repeated mid-sentence single-token names.
    cnt = Counter()
    rx = re.compile(r"(?<=[a-z0-9,;:]\s)([A-Z][a-z]{3,15})(?:'s)?(?![A-Za-z])")
    for t in texts:
        for m in rx.finditer(t):
            cnt[m.group(1)] += 1
    for n, c in cnt.items():
        if c >= min_count:
            add(n)

    return sorted(found.values(), key=str.casefold)


# ----------------------------------------------------------------------------------------------
# protection with placeholders
# ----------------------------------------------------------------------------------------------
def _entry_protector(en, he, kind, lc_words):
    words = en.split()
    esc = r'\s+'.join(re.escape(w) for w in words)
    tail = r"(?![A-Za-z0-9])"
    head = r"(?<![A-Za-z0-9])"
    if kind == 'phrase':
        rx = re.compile(head + esc + tail, re.I)
        return {'rx': rx, 'rx_ci': rx, 'he': he, 'len': len(en)}
    ambiguous = len(words) == 1 and en.lower() in lc_words
    if ambiguous:
        return {'rx': re.compile(r"(?<=[a-z0-9,;:]\s)" + esc + tail), 'rx_ci': None, 'he': he, 'len': len(en)}
    return {'rx': re.compile(head + esc + tail), 'rx_ci': re.compile(head + esc + tail, re.I), 'he': he, 'len': len(en)}


def build_protectors(glossary, idioms, lc_words):
    ps = []
    for v in glossary.values():
        ps.append(_entry_protector(v['en'], v['he'], 'name', lc_words))
    for v in idioms.values():
        ps.append(_entry_protector(v['en'], v['he'], 'phrase', lc_words))
    ps.sort(key=lambda p: -p['len'])
    return ps


def protect(text, protectors, ci):
    mapping = {}
    for p in protectors:
        rx = p['rx_ci'] if ci else p['rx']
        if rx is None or len(mapping) >= 18:
            continue

        def repl(m, p=p):
            for k, v in mapping.items():
                if v == p['he']:
                    return k
            ph = 'ZQ' + chr(65 + len(mapping))
            mapping[ph] = p['he']
            return ph
        text = rx.sub(repl, text)
    return text, mapping


PH_RX = re.compile(r'(?i)[ZX]E?\s?Q\s?([A-R])(?:[A-Z]{1,2})?(?=$|[\s:.,;!?])')



def restore(text, mapping):
    if not mapping:
        return text, True
    found = set()

    def repl(m):
        k = 'ZQ' + m.group(1).upper()
        if k in mapping:
            found.add(k)
            return mapping[k]
        return m.group(0)
    out = PH_RX.sub(repl, text)
    ok = all(k in found for k in mapping)
    if ok:
        for he in set(mapping.values()):
            if re.match(r'[\u05D0-\u05EA]', he):
                out = re.sub(
                    r'(?<![\u05D0-\u05EA])([\u05D1\u05DB\u05DC\u05DE\u05E9\u05D4\u05D5]{1,2})[-\u05BE](?=' + re.escape(he) + ')',
                    r'\1', out)
    return out, ok


# ----------------------------------------------------------------------------------------------
# blocks and segments
# ----------------------------------------------------------------------------------------------
class Block(object):
    __slots__ = ('id', 'start', 'end', 'sign', 'units', 'bullet', 'song', 'actor', 'foreign_tag')


def load_blocks(data, cfg):
    blocks = []
    for d in data.get('blocks', []):
        lines = d.get('lines') or []
        if isinstance(lines, str):
            lines = [lines]
        b = Block()
        b.id = int(d.get('id', len(blocks) + 1))
        b.start = int(d['start'])
        b.end = int(d['end'])
        b.actor = str(d.get('actor') or '').strip()
        raw = ' '.join(lines)
        b.song = ('\u266a' in raw) or ('\u266b' in raw)
        lines_no_ftag, ftag = extract_foreign_tag(lines)
        b.foreign_tag = ftag
        units, bullet = split_units([clean_text(l, cfg) for l in lines_no_ftag])
        b.units = [u for u in units if re.search(r'[A-Za-z0-9\u05D0-\u05EA]', u)]
        b.bullet = bullet
        b.sign = bool(d.get('sign'))
        if not b.units:
            continue
        blocks.append(b)
    return blocks


def drop_background_signs(blocks, cfg):
    dialogue = [b for b in blocks if not b.sign]
    kept, dropped = [], []
    for b in blocks:
        if b.sign:
            txt = ' '.join(b.units)
            if not re.search(r'[A-Za-z]{2}', txt):
                dropped.append(b)
                continue
            if cfg['skip_signs_with_dialogue'] and not KEEP_SIGN_RX.search(txt):
                if any(d.start < b.end and d.end > b.start for d in dialogue):
                    dropped.append(b)
                    continue
        kept.append(b)
    return kept, dropped


def _mergeable(b):
    return (not b.sign) and (not b.song) and (not b.bullet) and (not b.foreign_tag) and len(b.units) == 1


def _link(a, b, cfg):
    if not (_mergeable(a) and _mergeable(b)):
        return False
    if a.actor and b.actor and a.actor != b.actor:
        return False
    gap = b.start - a.end
    if gap < -200 or gap > cfg['merge_gap_ms']:
        return False
    at = a.units[0]
    bt = b.units[0]
    if TERMINAL_RX.search(at):
        return False
    if at.rstrip().endswith(','):
        return True
    if ELLIPSIS_START_RX.match(bt) and bt.lstrip().startswith(('...', '\u2026')):
        return True
    rest = ELLIPSIS_START_RX.sub('', bt)
    return bool(rest) and rest[0].islower()


def build_segments(blocks, cfg):
    segs = []
    i = 0
    n = len(blocks)
    while i < n:
        b = blocks[i]
        seg = {
            'blocks': [b], 'units': list(b.units), 'bullet': b.bullet,
            'sign': b.sign, 'actor': b.actor, 'foreign_tag': b.foreign_tag, 'weights': None
        }
        j = i
        if cfg['merge_sentences'] and _mergeable(b):
            chars = len(b.units[0])
            while j + 1 < n and len(seg['blocks']) < cfg['merge_max_blocks']:
                nb = blocks[j + 1]
                if not _link(blocks[j], nb, cfg):
                    break
                if chars + len(nb.units[0]) + 1 > cfg['merge_max_chars']:
                    break
                seg['blocks'].append(nb)
                chars += len(nb.units[0]) + 1
                j += 1
            if len(seg['blocks']) > 1:
                parts = [bb.units[0] for bb in seg['blocks']]
                seg['units'] = [join_texts(parts)]
                seg['weights'] = [max(1, len(re.sub(r'\s', '', p))) for p in parts]
        i = j + 1
        segs.append(seg)
    return segs


# ----------------------------------------------------------------------------------------------
# post processing and checks
# ----------------------------------------------------------------------------------------------
def post_process(s, fixes, is_female=False):
    s = HONORIFIC_RX.sub(lambda m: '-' + HONORIFICS[m.group(1).lower()], s)
    if is_female:
        for rx, rep in FEMALE_VERB_FIXES:
            s = rx.sub(rep, s)
    for rx, right in fixes:
        s = rx.sub(right, s)
    s = re.sub(r'\s+([.,!?:;\u2026])', r'\1', s)
    s = re.sub(r'([,;])(?=[^\s\d])', r'\1 ', s)
    s = re.sub(r'(?<=[\u05D0-\u05EA])"(?=[\u05D0-\u05EA])', '\u05F4', s)
    s = re.sub(r'\.{4,}', '...', s)
    return re.sub(r'\s{2,}', ' ', s).strip()


def looks_bad(src, out):
    if not out.strip():
        return True
    words = out.split()
    if len(words) >= 6:
        if Counter(words).most_common(1)[0][1] >= max(4, len(words) * 0.5):
            return True
    sl, ol = len(src.strip()), len(out.strip())
    if sl >= 12 and ol > sl * 3.0 + 20:
        return True
    if sl >= 15 and ol < sl * 0.15:
        return True
    return False


def latin_leftovers(he):
    bad = []
    for w in re.findall(r'[A-Za-z]{2,}', he):
        if not ALLOWED_LATIN_RX.match(w):
            bad.append(w)
    return bad


def apply_glossary_replacements(text, glossary):
    """Restore known names/terms even when the model damages a placeholder."""
    out = text
    entries = sorted(glossary.values(), key=lambda v: len(v.get('en', '')), reverse=True)
    for entry in entries:
        en, he = entry.get('en', ''), entry.get('he', '')
        if not en or not he:
            continue
        words = en.split()
        pattern = r'(?<![A-Za-z0-9])' + r'\s+'.join(re.escape(w) for w in words) + r'(?![A-Za-z0-9])'
        out = re.sub(pattern, lambda _m, value=he: value, out, flags=re.I)
    return out
# ----------------------------------------------------------------------------------------------
# translation engine
# ----------------------------------------------------------------------------------------------
class SpmTokenizer(object):
    """SentencePiece tokenizer used by the legacy OPUS-MT model."""
    def __init__(self, model_dir):
        self.src = spm.SentencePieceProcessor(model_file=os.path.join(model_dir, 'source.spm'))
        self.tgt = spm.SentencePieceProcessor(model_file=os.path.join(model_dir, 'target.spm'))
        self.source_prefix = None
        self.target_prefix = None

    def to_tokens(self, text):
        return self.src.encode(text, out_type=str) + ['</s>']

    def from_tokens(self, toks):
        return self.tgt.decode(toks)


class NllbTokenizer(object):
    """Use the official Hugging Face NLLB tokenizer to preserve its exact special-token order."""
    def __init__(self, model_dir, source_lang='eng_Latn', target_lang='heb_Hebr'):
        try:
            from transformers import AutoTokenizer
        except Exception as exc:
            raise RuntimeError('Transformers tokenizer is unavailable: %s' % exc)
        try:
            self.tokenizer = AutoTokenizer.from_pretrained(
                model_dir, src_lang=source_lang, tgt_lang=target_lang,
                local_files_only=True)
        except Exception as exc:
            raise RuntimeError(
                'NLLB tokenizer files are missing or invalid in %s. Run setup_nllb_model.bat first. %s'
                % (model_dir, exc))
        self.source_suffix = source_lang
        self.target_prefix = target_lang

    def to_tokens(self, text):
        token_ids = self.tokenizer.encode(text, add_special_tokens=True)
        return self.tokenizer.convert_ids_to_tokens(token_ids)

    def from_tokens(self, toks):
        tokens = list(toks)
        if tokens and tokens[0] == self.target_prefix:
            tokens = tokens[1:]
        token_ids = self.tokenizer.convert_tokens_to_ids(tokens)
        return self.tokenizer.decode(
            token_ids, skip_special_tokens=True,
            clean_up_tokenization_spaces=True)


class Engine(object):
    def __init__(self, translator, tokenizer, cfg):
        self.tr = translator
        self.tok = tokenizer
        self.cfg = cfg
        self.cache = {}

    def _split_long_tokens(self, tokens, limit=190):
        """Split long input while preserving model-specific language and EOS tokens."""
        raw = list(tokens)
        source_suffix = getattr(self.tok, 'source_suffix', None)
        if source_suffix and raw and raw[-1] == source_suffix:
            raw = raw[:-1]
        has_eos = bool(raw and raw[-1] == '</s>')
        body = raw[:-1] if has_eos else raw

        def pack(part):
            packed = list(part)
            if has_eos or source_suffix:
                packed.append('</s>')
            if source_suffix:
                packed.append(source_suffix)
            return packed

        if len(body) <= limit:
            return [pack(body)]
        chunks = []
        while len(body) > limit:
            cut = limit
            # Prefer sentence boundaries, then word boundaries.
            for i in range(limit, max(1, limit // 2), -1):
                if body[i - 1].rstrip().endswith(('.', '!', '?', ';', ':', '…')):
                    cut = i
                    break
            else:
                for i in range(limit, max(1, limit // 2), -1):
                    if body[i].startswith('▁'):
                        cut = i
                        break
            if cut <= 0:
                cut = limit
            chunks.append(pack(body[:cut]))
            body = body[cut:]
        if body:
            chunks.append(pack(body))
        return chunks

    def translate(self, texts, beam=None, nrng=None):
        beam = beam or self.cfg['beam_size']
        nrng = self.cfg['no_repeat_ngram'] if nrng is None else nrng
        res = [None] * len(texts)
        todo = {}
        for i, t in enumerate(texts):
            if not t.strip():
                res[i] = ''
                continue
            k = (t, beam, nrng)
            if k in self.cache:
                res[i] = self.cache[k]
            else:
                todo.setdefault(t, []).append(i)
        if not todo:
            return res

        uniq = list(todo.keys())
        chunks_by_text = {}
        flat = []
        owners = []
        for t in uniq:
            toks = self.tok.to_tokens(t)
            chunks = self._split_long_tokens(toks, limit=190)
            chunks_by_text[t] = len(chunks)
            for chunk in chunks:
                flat.append(chunk)
                owners.append(t)

        order = sorted(range(len(flat)), key=lambda j: len(flat[j]))
        ordered_batch = [flat[j] for j in order]
        translate_kwargs = {
            'beam_size': beam,
            'no_repeat_ngram_size': nrng,
            'max_decoding_length': self.cfg.get('max_decoding_length', 384),
            'max_batch_size': self.cfg['batch_tokens'],
            'batch_type': 'tokens',
        }
        if getattr(self.tok, 'target_prefix', None):
            translate_kwargs['target_prefix'] = [[self.tok.target_prefix] for _ in ordered_batch]
        results = self.tr.translate_batch(ordered_batch, **translate_kwargs)
        translated_chunks = [None] * len(flat)
        for j, r in zip(order, results):
            translated_chunks[j] = self.tok.from_tokens(r.hypotheses[0])

        out_map = {}
        cursor = 0
        for t in uniq:
            count = chunks_by_text[t]
            pieces = [x.strip() for x in translated_chunks[cursor:cursor + count] if x and x.strip()]
            out_map[t] = ' '.join(pieces)
            cursor += count

        for t, idxs in todo.items():
            self.cache[(t, beam, nrng)] = out_map[t]
            for i in idxs:
                res[i] = out_map[t]
        return res


def load_engine(cfg):
    import site
    for sp in site.getsitepackages():
        for sub in ('cublas', 'cudnn', 'cuda_runtime'):
            dll_dir = os.path.join(sp, 'nvidia', sub, 'bin')
            if os.path.isdir(dll_dir):
                os.environ['PATH'] = dll_dir + os.pathsep + os.environ.get('PATH', '')
                if hasattr(os, 'add_dll_directory'):
                    try:
                        os.add_dll_directory(dll_dir)
                    except Exception:
                        pass
    import ctranslate2
    model_dir = cfg['model_dir']

    if not os.path.isdir(model_dir):
        raise RuntimeError('Model folder not found: %s  (run setup_nllb_model.bat first)' % model_dir)
    model_type = str(cfg.get('model_type', 'opus')).strip().lower()
    if model_type == 'nllb':
        tok = NllbTokenizer(
            model_dir,
            source_lang=cfg.get('source_lang', 'eng_Latn'),
            target_lang=cfg.get('target_lang', 'heb_Hebr'))
    elif model_type in ('opus', 'opus-mt', 'marian'):
        tok = SpmTokenizer(model_dir)
    else:
        raise RuntimeError('Unsupported model_type: %s (use nllb or opus)' % model_type)

    wanted = cfg.get('device', 'auto')
    attempts = []
    if wanted in ('auto', 'cuda'):
        attempts.append(('cuda', 'auto'))
    if wanted in ('auto', 'cpu', 'cuda'):
        attempts.append(('cpu', 'int8'))
    last = None
    for device, ctype in attempts:
        try:
            if device == 'cuda' and ctranslate2.get_cuda_device_count() < 1:
                continue
            tr = ctranslate2.Translator(model_dir, device=device, compute_type=ctype)
            eng = Engine(tr, tok, cfg)
            probe = eng.translate(['Hello, how are you?'])[0]
            if not probe:
                raise RuntimeError('empty probe translation')
            log('  [i] Engine ready on %s (%s).' % (device.upper(), ctype))

            eng.cache.clear()
            return eng
        except Exception as e:
            last = e
            log('  [!] %s not usable (%s) - trying next option' % (device.upper(), str(e).splitlines()[0][:160]))
    raise RuntimeError('No usable device for the translation model: %s' % last)


# ----------------------------------------------------------------------------------------------
# one episode
# ----------------------------------------------------------------------------------------------
def process_job(job, cfg, engine, idioms, fixes):
    t0 = time.time()
    with open(job['input'], encoding='utf-8-sig') as f:
        data = json.load(f)
    blocks = load_blocks(data, cfg)
    n_in = len(blocks)
    blocks, dropped = drop_background_signs(blocks, cfg)
    if not blocks:
        raise RuntimeError('no text blocks to translate')

    # ---- names & gender lookup ---------------------------------------------------------------
    glossary = read_glossary(job.get('glossary_files', []))
    all_units = [u for b in blocks if not b.sign and not CREDIT_LABEL_RX.search(' '.join(b.units)) for u in b.units]
    new_names = {}
    if cfg['protect_names'] and cfg['auto_names']:
        auto = detect_names(all_units, blocks, glossary, cfg['name_min_count'])
        if auto:
            for en, he in guess_hebrew_names(auto, engine).items():
                glossary[en.lower()] = {'en': en, 'he': he, 'locked': False, 'gender': ''}
                new_names[en] = he
    blob = '\n'.join(all_units)
    lc_words = set(re.findall(r"\b[a-z][a-z']*\b", blob))
    protectors = build_protectors(glossary if cfg['protect_names'] else {}, idioms, lc_words)

    # ---- segments and source texts -----------------------------------------------------------
    segs = build_segments(blocks, cfg)
    recs = []
    for seg in segs:
        seg['recs'] = []
        actor_key = re.sub(r"\s+", " ", seg['actor']).strip().casefold()
        actor_entry = glossary.get(actor_key)
        is_female = bool(actor_entry and actor_entry.get('gender') == 'F')
        for u in seg['units']:
            caps = is_caps(u)
            prot, mapping = protect(u, protectors, caps)
            r = {'orig': u, 'caps': caps, 'map': mapping, 'is_female': is_female,
                 'src': fix_caps(prot) if cfg['fix_caps'] else prot,
                 'plain': fix_caps(u) if cfg['fix_caps'] else u, 'flags': []}
            recs.append(r)
            seg['recs'].append(r)

    t1 = time.time()
    outs = engine.translate([r['src'] for r in recs])
    for r, o in zip(recs, outs):
        r['out'] = o

    # ---- placeholders lost -> translate again without protection -----------------------------
    lost = [r for r in recs if r['map'] and not restore(r['out'], r['map'])[1]]
    with_map = len([r for r in recs if r['map']])
    if lost:
        for r, o in zip(lost, engine.translate([r['plain'] for r in lost])):
            r['out'] = apply_glossary_replacements(o, glossary)
            r['map'] = {}
            r['flags'].append('name protection failed; glossary restored after retry')
        if with_map >= 10 and len(lost) / float(with_map) > 0.5:
            log('  [!] The model did not keep %d of %d name placeholders - names are less consistent in this episode.'
                % (len(lost), with_map))

    # ---- degenerate outputs -> second try with other settings --------------------------------
    bad = [r for r in recs if looks_bad(r['plain'], r['out'])]
    if bad:
        retry = engine.translate([r['src'] for r in bad], beam=2, nrng=3)
        for r, o in zip(bad, retry):
            if not looks_bad(r['plain'], o):
                r['out'] = o
            else:
                r['flags'].append('suspicious length/repetition')

    # ---- finish texts ------------------------------------------------------------------------
    for r in recs:
        txt, ok = restore(r['out'], r['map'])
        txt = apply_glossary_replacements(txt, glossary)
        txt = post_process(txt, fixes, is_female=r['is_female'])
        r['he'] = txt
        if latin_leftovers(txt):
            r['flags'].append('Latin letters left')
        if not txt:
            r['flags'].append('empty')

    # ---- assemble blocks ---------------------------------------------------------------------
    out_blocks = []
    suspects = []

    def note(block, rec):
        if rec['flags']:
            suspects.append({'time': block.start, 'en': rec['orig'], 'he': rec['he'], 'why': ', '.join(rec['flags'])})

    for seg in segs:
        texts = [r['he'] for r in seg['recs']]
        if seg['sign']:
            joined_sign = ' '.join(t for t in texts if t).strip()
            if joined_sign.startswith('[') and joined_sign.endswith(']'):
                lines = [joined_sign]
            elif joined_sign:
                lines = [cfg['sign_open'] + joined_sign + cfg['sign_close']]
            else:
                lines = []
        elif seg['bullet']:
            lines = [BULLET + ' ' + t for t in texts if t]
        else:
            lines = []
            for t in texts:
                if not t:
                    continue
                if seg['foreign_tag']:
                    t = '%s (%s)' % (t, seg['foreign_tag'])
                lines.append(t)
        if not lines:
            continue
        blks = seg['blocks']
        if len(blks) == 1:
            out_blocks.append({'start': blks[0].start, 'end': blks[0].end, 'lines': lines})
            note(blks[0], seg['recs'][0])
            if len(seg['recs']) > 1:
                for r in seg['recs'][1:]:
                    note(blks[0], r)
            continue
        parts = split_he(texts[0], seg['weights'])
        if parts is None:
            out_blocks.append({'start': blks[0].start, 'end': blks[-1].end, 'lines': [texts[0]]})
            seg['recs'][0]['flags'].append('merged sentence kept in one block')
        else:
            for b, part in zip(blks, parts):
                out_blocks.append({'start': b.start, 'end': b.end, 'lines': [part]})
        note(blks[0], seg['recs'][0])

    out_blocks.sort(key=lambda x: (x['start'], x['end']))
    result = {
        'blocks': out_blocks,
        'suspects': suspects,
        'new_names': new_names,
        'dropped_signs': [' '.join(b.units) for b in dropped][:200],
        'stats': {
            'blocks_in': n_in, 'blocks_out': len(out_blocks), 'segments': len(segs), 'texts': len(recs),
            'signs_dropped': len(dropped), 'names_auto': len(new_names), 'placeholders_lost': len(lost),
            'seconds': round(time.time() - t0, 1), 'seconds_translate': round(time.time() - t1, 1),
        },
    }
    with open(job['output'], 'w', encoding='utf-8') as f:
        json.dump(result, f, ensure_ascii=False)
    if new_names:
        append_pairs(job.get('auto_glossary_file', ''), new_names)
    return result


# ----------------------------------------------------------------------------------------------
def main():
    if len(sys.argv) < 2:
        log('usage: local_translate.py manifest.json')
        return 2
    with open(sys.argv[1], encoding='utf-8-sig') as f:
        manifest = json.load(f)
    cfg = dict(DEFAULTS)
    cfg.update(manifest.get('settings', {}))

    t = time.time()
    try:
        engine = load_engine(cfg)
    except Exception as e:
        log('  [X] %s' % e)
        return 2
    log('  [i] model loaded in %.1fs' % (time.time() - t))

    idioms = read_pairs_file(cfg.get('idioms_file', ''))
    fixes = load_fixes(cfg.get('fixes_file', ''))
    if idioms or fixes:
        log('  [i] Idioms.txt: %d entries | Fixes.txt: %d entries' % (len(idioms), len(fixes)))

    failed = 0
    jobs_list = manifest.get('jobs', [])
    total_jobs = len(jobs_list)
    for idx, job in enumerate(jobs_list, 1):
        name = job.get('name', job.get('input', '?'))
        try:
            res = process_job(job, cfg, engine, idioms, fixes)
            s = res['stats']
            log('  [%d/%d] %s | %d lines | %.1fs | %d suspects'
                % (idx, total_jobs, name, s['blocks_out'], s['seconds'], len(res['suspects'])))
            log('@@JOB_DONE:%d@@' % idx)
        except Exception as e:
            failed += 1
            log('  [%d/%d] [X] %s failed: %s' % (idx, total_jobs, name, e))
            traceback.print_exc()

    return 1 if failed else 0


if __name__ == '__main__':
    sys.exit(main())
