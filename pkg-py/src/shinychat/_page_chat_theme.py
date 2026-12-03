from __future__ import annotations

import functools
import hashlib
import importlib.util
import pathlib
import re
import warnings
from typing import TYPE_CHECKING

if TYPE_CHECKING:
    from collections.abc import Callable

    from shiny.ui import Theme

_DEFAULT_CSS_PATH = (
    pathlib.Path(__file__).parent / "_theme" / "page-chat-default.css"
)
_FINGERPRINT_HEADER = "/* shinychat-default-theme: shiny-preset-sha256={} */\n"
_FINGERPRINT_RE = re.compile(
    r"^/\* shinychat-default-theme: shiny-preset-sha256=(\w+) \*/"
)

_PAGE_CHAT_THEME_DEFAULTS = {
    "font-family-sans-serif": (
        'ui-sans-serif, system-ui, -apple-system, BlinkMacSystemFont, "Segoe UI", '
        "sans-serif"
    ),
    "font-family-base": "$font-family-sans-serif",
    "font-family-monospace": (
        'ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, "Liberation Mono", '
        '"Courier New", monospace'
    ),
    "web-font-path": False,
    "shiny-chat-page-header-height": "3.25rem",
    "shiny-chat-page-header-padding-y": "0.25rem",
    "shiny-chat-page-sidebar-padding": "0.875rem",
    "shiny-chat-page-title-gap": "0.375rem",
    "shiny-chat-page-title-font-size": "0.9375rem",
    "shiny-chat-page-title-font-weight": 600,
    "shiny-chat-page-controls-gap": "0.375rem",
    "shiny-chat-page-nav-link-gap": "0.3125rem",
    "shiny-chat-page-nav-link-padding-y": "0.375rem",
    "shiny-chat-page-nav-link-padding-x": "0.625rem",
    "shiny-chat-page-nav-link-font-size": "0.875rem",
    "shiny-chat-page-nav-link-font-weight": 500,
    "shiny-chat-page-panel-padding-block": "1.25rem",
    "shiny-chat-page-panel-padding-block-mobile": "1rem",
    "shiny-chat-page-panel-padding-inline": "1rem",
    "shiny-chat-page-fill-padding": (
        'unquote("max(1rem, env(safe-area-inset-left), '
        'env(safe-area-inset-right))")'
    ),
    "shiny-chat-page-input-padding-bottom": (
        'unquote("max(1rem, env(safe-area-inset-bottom))")'
    ),
    "shiny-chat-page-surface-bg": "var(--bs-body-bg)",
    "shiny-chat-page-sidebar-bg": "var(--bs-secondary-bg)",
    "shiny-chat-page-canvas-bg": "var(--bs-tertiary-bg)",
    "shiny-chat-page-drawer-bg": "var(--shiny-chat-page-surface-bg)",
    "shiny-chat-page-drawer-box-shadow": "none",
    "shiny-chat-page-drawer-header-bg": "var(--shiny-chat-page-canvas-bg)",
    "shiny-chat-suggestion-card-border-radius": "var(--bs-border-radius)",
    "shiny-chat-user-message-border-radius": "var(--bs-border-radius)",
    "shiny-chat-user-message-padding": "0.5rem 0.75rem",
    "shiny-chat-user-assistant-gap-reduction": "0.5rem",
}

# Keep this Sass in sync with the equivalent rules in pkg-r/R/page_chat_theme.R.
# Python and R inject runtime Sass through different framework APIs, so sharing
# a source file would add package-path and runtime dependency complexity.
_PAGE_CHAT_THEME_RULES = """
:root {
  --shiny-chat-page-header-height: #{$shiny-chat-page-header-height};
  --shiny-chat-page-header-padding-y: #{$shiny-chat-page-header-padding-y};
  --shiny-chat-page-sidebar-padding: #{$shiny-chat-page-sidebar-padding};
  --shiny-chat-page-title-gap: #{$shiny-chat-page-title-gap};
  --shiny-chat-page-title-font-size: #{$shiny-chat-page-title-font-size};
  --shiny-chat-page-title-font-weight: #{$shiny-chat-page-title-font-weight};
  --shiny-chat-page-controls-gap: #{$shiny-chat-page-controls-gap};
  --shiny-chat-page-nav-link-gap: #{$shiny-chat-page-nav-link-gap};
  --shiny-chat-page-nav-link-padding-y: #{$shiny-chat-page-nav-link-padding-y};
  --shiny-chat-page-nav-link-padding-x: #{$shiny-chat-page-nav-link-padding-x};
  --shiny-chat-page-nav-link-font-size: #{$shiny-chat-page-nav-link-font-size};
  --shiny-chat-page-nav-link-font-weight: #{$shiny-chat-page-nav-link-font-weight};
  --shiny-chat-page-panel-padding-block: #{$shiny-chat-page-panel-padding-block};
  --shiny-chat-page-panel-padding-block-mobile: #{$shiny-chat-page-panel-padding-block-mobile};
  --shiny-chat-page-panel-padding-inline: #{$shiny-chat-page-panel-padding-inline};
  --shiny-chat-page-fill-padding: #{$shiny-chat-page-fill-padding};
  --shiny-chat-page-input-padding-bottom: #{$shiny-chat-page-input-padding-bottom};
  --shiny-chat-page-surface-bg: #{$shiny-chat-page-surface-bg};
  --shiny-chat-page-sidebar-bg: #{$shiny-chat-page-sidebar-bg};
  --shiny-chat-page-canvas-bg: #{$shiny-chat-page-canvas-bg};
  --shiny-chat-page-drawer-bg: #{$shiny-chat-page-drawer-bg};
  --shiny-chat-page-drawer-box-shadow: #{$shiny-chat-page-drawer-box-shadow};
  --shiny-chat-page-drawer-header-bg: #{$shiny-chat-page-drawer-header-bg};
  --shiny-chat-suggestion-card-border-radius: #{$shiny-chat-suggestion-card-border-radius};
  --shiny-chat-user-message-border-radius: #{$shiny-chat-user-message-border-radius};
  --shiny-chat-user-message-padding: #{$shiny-chat-user-message-padding};
  --shiny-chat-user-assistant-gap-reduction: #{$shiny-chat-user-assistant-gap-reduction};
}

shiny-chat-page :is(
  .shiny-chat-page-header,
  .shiny-chat-page-sidebar,
  .shiny-chat-page-panel
) :is(.form-control, .form-select) {
  border-color: var(--bs-border-color, currentcolor);
  border-radius: var(--bs-border-radius-sm, 0.25rem);
}

shiny-chat-page :is(
  .shiny-chat-page-header,
  .shiny-chat-page-sidebar,
  .shiny-chat-page-panel
) :is(.form-control, .form-select):focus {
  border-color: var(--bs-primary, #0d6efd);
  box-shadow: 0 0 0 0.2rem color-mix(
    in srgb,
    var(--bs-primary, #0d6efd) 32%,
    transparent
  );
}

.shiny-chat-page-home > shiny-chat-container {
  --shiny-chat-fill-padding: var(--shiny-chat-page-fill-padding);
  --shiny-chat-input-padding-bottom: var(--shiny-chat-page-input-padding-bottom);
}

.shiny-chat-page-home .shiny-chat-drawer {
  background: var(--shiny-chat-page-drawer-bg);
  box-shadow: var(--shiny-chat-page-drawer-box-shadow);
}

.shiny-chat-page-home .shiny-chat-drawer-header {
  background: var(--shiny-chat-page-drawer-header-bg);
}
"""


@functools.cache
def _shiny_preset_fingerprint() -> str:
    from shiny.ui import Theme

    css = Theme(preset="shiny")._read_precompiled_css()
    return hashlib.sha256(css.encode()).hexdigest()[:16]


@functools.cache
def _use_precompiled_default() -> bool:
    with open(_DEFAULT_CSS_PATH, encoding="utf-8") as f:
        match = _FINGERPRINT_RE.match(f.readline())

    if match and match.group(1) == _shiny_preset_fingerprint():
        return True

    if importlib.util.find_spec("sass") is not None:
        return False

    warnings.warn(
        "The installed version of Shiny has a different theme than the one "
        "shinychat's precompiled default page_chat theme was built against. "
        "Install libsass (`pip install 'shinychat[theme]'`) to compile the "
        "theme for your version of Shiny.",
        stacklevel=2,
    )
    return True


def _add_page_chat_sass(
    theme: Theme, variables: dict[str, str | float | int | bool | None]
) -> None:
    theme.add_defaults(**_PAGE_CHAT_THEME_DEFAULTS)
    theme.add_defaults(**variables)
    theme.add_rules(_PAGE_CHAT_THEME_RULES)


@functools.cache
def _page_chat_theme_class() -> "Callable[..., Theme]":
    from shiny.ui import Theme

    class _PageChatTheme(Theme):
        def __init__(
            self,
            preset: str | None = "shiny",
            **variables: str | float | int | bool | None,
        ) -> None:
            super().__init__(preset=preset, name="shinychat-page")
            _add_page_chat_sass(self, variables)
            self._default_sass = not variables
            self._baseline = self._customization_counts()

        def _customization_counts(self) -> tuple[int, int, int, int]:
            return (
                len(self._functions),
                len(self._defaults),
                len(self._mixins),
                len(self._rules),
            )

        def _can_use_precompiled(self) -> bool:
            return (
                self._preset == "shiny"
                and self._default_sass
                and self._customization_counts() == self._baseline
                and _use_precompiled_default()
            )

        def _dep_css_precompiled_path(self) -> pathlib.Path:
            return _DEFAULT_CSS_PATH

    return _PageChatTheme


def _compile_default_css() -> str:
    from shiny.ui import Theme

    theme = Theme(preset="shiny", name="shinychat-page")
    _add_page_chat_sass(theme, {})
    return (
        _FINGERPRINT_HEADER.format(_shiny_preset_fingerprint()) + theme.to_css()
    )


def page_chat_theme(
    preset: str | None = "shiny",
    **variables: str | float | int | bool | None,
) -> "Theme":
    """
    Create a theme for :func:`~shinychat.page_chat`.

    The default layers page-scoped surface, chat-radius, and density tokens and
    system typography over Shiny's ``"shiny"`` preset, and is served from
    precompiled CSS. Pass another ``preset`` or Sass-variable overrides to apply
    application branding while retaining the page-chat layout treatment; this
    compiles Sass at runtime and requires ``libsass`` (install it with
    ``pip install "shinychat[theme]"``). Pass a :class:`shiny.ui.Theme`
    directly to :func:`~shinychat.page_chat` to use a completely custom theme.

    Parameters
    ----------
    preset
        A Shiny or Bootswatch preset name.
    **variables
        Sass-variable overrides. Keys may use either ``snake_case`` or
        ``kebab-case`` names.

    Returns
    -------
    :
        A :class:`shiny.ui.Theme` suitable for ``page_chat(theme=)``.
    """
    return _page_chat_theme_class()(preset=preset, **variables)
