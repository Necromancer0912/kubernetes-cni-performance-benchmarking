#!/usr/bin/env python3
"""Shared matplotlib style settings for project plotting scripts."""

import matplotlib.pyplot as plt
from matplotlib import font_manager


def pick_font_family() -> str:
    preferred = (
        "Iosevka",
        "Iosevka NFP",
        "Iosevka Nerd Font",
        "DejaVu Sans Mono",
        "DejaVu Sans",
    )
    installed = {f.name for f in font_manager.fontManager.ttflist}
    for family in preferred:
        if family in installed:
            return family
    return "DejaVu Sans"


def apply_plot_style() -> None:
    plt.rcParams.update({
        "font.family": pick_font_family(),
        "font.size": 11,
        "axes.titlesize": 13,
        "axes.labelsize": 12,
        "xtick.labelsize": 10,
        "ytick.labelsize": 10,
        "legend.fontsize": 10,
        "figure.dpi": 150,
        "axes.spines.top": False,
        "axes.spines.right": False,
        "axes.grid": True,
        "grid.color": "#e0e0e0",
        "grid.linewidth": 0.6,
        "axes.axisbelow": True,
    })
