#!/usr/bin/env python3
"""Compatibility shim for shared CNI analysis utilities.

This project stores the implementation in `G_2_cni_analysis_common.py`, but
plot/analysis scripts import `cni_analysis_common`. Re-export symbols from the
numbered module path so existing imports keep working.
"""

from importlib.util import module_from_spec, spec_from_file_location
from pathlib import Path


_IMPL_PATH = Path(__file__).with_name("G_2_cni_analysis_common.py")
_SPEC = spec_from_file_location("_cni_analysis_common_impl", _IMPL_PATH)
if _SPEC is None or _SPEC.loader is None:
    raise ImportError(f"Unable to load shared analysis module: {_IMPL_PATH}")

_IMPL = module_from_spec(_SPEC)
_SPEC.loader.exec_module(_IMPL)

_NAMES = getattr(_IMPL, "__all__", None)
if _NAMES is None:
    _NAMES = [name for name in dir(_IMPL) if not name.startswith("_")]

globals().update({name: getattr(_IMPL, name) for name in _NAMES})
__all__ = list(_NAMES)
