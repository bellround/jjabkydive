"""Resolve Mathbong credentials without exposing config contents in errors."""

import json
import os
from pathlib import Path
import re


def _jsonc(text: str):
    # Skip whole strings so escapes, URLs and comment-like key text survive.
    decoder = json.JSONDecoder()
    out = []
    i = 0
    while i < len(text):
        if text[i] == '"':
            _, end = decoder.raw_decode(text, i)
            out.append(text[i:end])
            i = end
        elif text.startswith('//', i):
            i += 2
            while i < len(text) and text[i] not in '\r\n':
                i += 1
        elif text.startswith('/*', i):
            i = text.index('*/', i + 2) + 2
        elif text[i] in ' \t\r\n':
            i += 1
        else:
            if text[i] in '}]' and out and out[-1] == ',':
                if len(out) < 2 or out[-2] in ('[', '{', ','):
                    raise ValueError
                out.pop()
            if text[i] in '{}[]:,':
                out.append(text[i])
                i += 1
            else:
                start = i
                while i < len(text) and text[i] not in ' \t\r\n{}[]:,"/':
                    i += 1
                if start == i:
                    raise ValueError
                out.append(text[start:i])
    return json.loads(' '.join(out), parse_constant=_invalid_constant, object_pairs_hook=_unique)


def _unique(pairs):
    obj = dict(pairs)
    if len(obj) != len(pairs):
        raise ValueError
    return obj


def _invalid_constant(_):
    raise ValueError


def _configured_key() -> str:
    directory = Path.home() / '.config' / 'opencode'
    for filename in ('opencode.jsonc', 'opencode.json'):
        try:
            text = (directory / filename).read_text(encoding='utf-8-sig')
        except FileNotFoundError:
            continue
        node = _jsonc(text)
        for field in ('provider', 'mathbong', 'options', 'apiKey'):
            if not isinstance(node, dict):
                raise ValueError
            if field not in node:
                break
            node = node[field]
        else:
            if not isinstance(node, str):
                raise ValueError
            key = node.strip()
            ref = re.fullmatch(r'\{env:([A-Za-z_][A-Za-z0-9_]*)\}', key)
            if ref:
                return os.environ.get(ref[1], '').strip()
            if '{' in key or '}' in key:
                raise ValueError
            return key
    return ''


def settings() -> tuple[str, str]:
    model = os.environ.get('MATHBONG_MODEL', '').strip() or 'codex-gpt-6.3-astra'
    try:
        key = os.environ.get('MATHBONG_API_KEY', '').strip() or _configured_key()
    except (OSError, ValueError, RuntimeError, OverflowError):
        raise RuntimeError('매쓰봉 설정을 읽을 수 없어요. 설정 파일을 확인해 주세요.') from None
    if not key or not key.isprintable() or not model.isprintable():
        raise RuntimeError('매쓰봉 API 키와 모델 설정을 확인해 주세요.')
    return key, model
