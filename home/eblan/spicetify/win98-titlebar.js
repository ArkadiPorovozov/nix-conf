// Win98Dark titlebar + forced Monocraft font for Spotify (Spicetify extension).
// Adds a 26px Win98-style title strip above Spotify's UI with working
// minimize/maximize/close buttons and keeps Monocraft applied even if
// user.css fonts are overridden by Spotify's own stylesheets.
(function Win98SpotifyChrome() {
  "use strict";

  const BAR_ID = "win98-spotify-titlebar";
  const STYLE_ID = "win98-spotify-chrome-style";
  const WINDOW_STATE_SERVICE = "spotify.desktop.window_state_esperanto.proto.DesktopWindowState";

  const FONT_FACE = `
@font-face {
  font-family: "Win98Mono";
  src: local("Monocraft"), local("Monocraft Regular"), local("Monocraft-Regular"),
       local("Monocraft No Ligatures"), local("Monocraft Nerd Font"),
       local("Monocraft NL"), local("Monocraft-Light");
  font-weight: 100 900;
  font-style: normal;
}
@font-face {
  font-family: "SpotifyMixUI";
  src: local("Monocraft"), local("Monocraft Regular"), local("Monocraft-Regular"),
       local("Monocraft Nerd Font");
  font-weight: 100 900;
}
@font-face {
  font-family: "SpotifyMixUITitle";
  src: local("Monocraft"), local("Monocraft Regular"), local("Monocraft-Regular"),
       local("Monocraft Nerd Font");
  font-weight: 100 900;
}
@font-face {
  font-family: "SpotifyMix";
  src: local("Monocraft"), local("Monocraft Regular"), local("Monocraft-Regular"),
       local("Monocraft Nerd Font");
  font-weight: 100 900;
}
@font-face {
  font-family: "CircularSp";
  src: local("Monocraft"), local("Monocraft Regular"), local("Monocraft-Regular"),
       local("Monocraft Nerd Font");
  font-weight: 100 900;
}
@font-face {
  font-family: "CircularSp-Arab";
  src: local("Monocraft"), local("Monocraft Regular"), local("Monocraft-Regular");
  font-weight: 100 900;
}
@font-face {
  font-family: "CircularSp-Hebr";
  src: local("Monocraft"), local("Monocraft Regular"), local("Monocraft-Regular");
  font-weight: 100 900;
}
@font-face {
  font-family: "CircularSp-Cyrl";
  src: local("Monocraft"), local("Monocraft Regular"), local("Monocraft-Regular");
  font-weight: 100 900;
}
@font-face {
  font-family: "CircularSp-Grek";
  src: local("Monocraft"), local("Monocraft Regular"), local("Monocraft-Regular");
  font-weight: 100 900;
}
@font-face {
  font-family: "CircularSp-Deva";
  src: local("Monocraft"), local("Monocraft Regular"), local("Monocraft-Regular");
  font-weight: 100 900;
}
html, body, body *, body *::before, body *::after,
button, input, select, textarea, [role="button"], [role="menuitem"],
.main-contextMenu-menuItemButton, .main-contextMenu-menu,
.main-userWidget-box, .main-nowPlayingBar-container,
.main-globalNav-searchInputContainer input {
  font-family: "Win98Mono", "Monocraft", monospace !important;
}
* {
  --encore-font-family: "Win98Mono", "Monocraft", monospace !important;
  --encore-font-family-body: "Win98Mono", "Monocraft", monospace !important;
  --encore-font-family-title: "Win98Mono", "Monocraft", monospace !important;
  --encore-body-font-stack: "Win98Mono", "Monocraft", monospace !important;
  --encore-title-font-stack: "Win98Mono", "Monocraft", monospace !important;
  --font-family: "Win98Mono", "Monocraft", monospace !important;
  --fallback-fonts: "Win98Mono", "Monocraft", monospace !important;
}
`;

  const CHROME_CSS = `
html, body {
  width: 100% !important;
  height: 100% !important;
  overflow: hidden !important;
}
body {
  padding-top: 26px !important;
  box-sizing: border-box !important;
  background-color: #101010 !important;
}
#main, .Root {
  height: 100% !important;
  max-height: 100% !important;
}
.Root__top-container {
  height: calc(100vh - 26px) !important;
  max-height: calc(100vh - 26px) !important;
}
#win98-spotify-titlebar {
  position: fixed !important;
  top: 0 !important;
  left: 0 !important;
  right: 0 !important;
  height: 26px !important;
  min-height: 26px !important;
  max-height: 26px !important;
  display: flex !important;
  align-items: center !important;
  justify-content: center !important;
  background-color: #242424 !important;
  background-image: none !important;
  color: #ffffff !important;
  font-family: "Win98Mono", "Monocraft", monospace !important;
  font-size: 12px !important;
  font-weight: 400 !important;
  line-height: 26px !important;
  z-index: 2147483647 !important;
  user-select: none !important;
  -webkit-user-select: none !important;
  -webkit-app-region: drag !important;
  box-sizing: border-box !important;
  border: none !important;
  box-shadow: none !important;
  padding: 0 !important;
  margin: 0 !important;
}
#win98-spotify-titlebar .win98-spotify-title {
  display: block !important;
  max-width: calc(100vw - 160px) !important;
  overflow: hidden !important;
  text-overflow: ellipsis !important;
  white-space: nowrap !important;
  color: #ffffff !important;
  font-family: "Win98Mono", "Monocraft", monospace !important;
  font-size: 12px !important;
  font-weight: 400 !important;
  line-height: 26px !important;
  text-align: center !important;
  pointer-events: none !important;
  -webkit-app-region: drag !important;
}
#win98-spotify-titlebar .win98-spotify-buttons {
  position: absolute !important;
  top: 0 !important;
  right: 0 !important;
  height: 26px !important;
  display: flex !important;
  align-items: center !important;
  justify-content: flex-end !important;
  gap: 0 !important;
  margin: 0 !important;
  padding: 0 !important;
  -webkit-app-region: no-drag !important;
}
#win98-spotify-titlebar .win98-spotify-btn {
  position: relative !important;
  display: inline-flex !important;
  align-items: center !important;
  justify-content: center !important;
  width: 20px !important;
  height: 20px !important;
  min-width: 20px !important;
  min-height: 20px !important;
  max-width: 20px !important;
  max-height: 20px !important;
  margin: 1px !important;
  padding: 0 !important;
  background-color: transparent !important;
  background-image: none !important;
  border: none !important;
  border-radius: 0 !important;
  box-shadow: none !important;
  outline: none !important;
  color: #ffffff !important;
  font-family: "Win98Mono", "Monocraft", monospace !important;
  cursor: pointer !important;
  -webkit-app-region: no-drag !important;
}
#win98-spotify-titlebar .win98-spotify-btn:hover {
  background-color: #1a1a1a !important;
}
#win98-spotify-titlebar .win98-spotify-btn:active {
  background-color: #101010 !important;
}
#win98-spotify-titlebar .win98-spotify-btn.min::before {
  content: "" !important;
  position: absolute !important;
  left: 5px !important;
  bottom: 5px !important;
  width: 10px !important;
  height: 2px !important;
  background-color: #ffffff !important;
}
#win98-spotify-titlebar .win98-spotify-btn.max::before {
  content: "" !important;
  position: absolute !important;
  left: 5px !important;
  top: 5px !important;
  width: 10px !important;
  height: 10px !important;
  border: 1px solid #ffffff !important;
  box-sizing: border-box !important;
  background-color: transparent !important;
}
#win98-spotify-titlebar .win98-spotify-btn.max.restore::before {
  left: 7px !important;
  top: 4px !important;
  width: 8px !important;
  height: 8px !important;
}
#win98-spotify-titlebar .win98-spotify-btn.max.restore::after {
  content: "" !important;
  position: absolute !important;
  left: 4px !important;
  top: 7px !important;
  width: 8px !important;
  height: 8px !important;
  border: 1px solid #ffffff !important;
  border-top-color: transparent !important;
  border-right-color: transparent !important;
  box-sizing: border-box !important;
  background-color: transparent !important;
}
#win98-spotify-titlebar .win98-spotify-btn.close span {
  display: block !important;
  color: #ff5555 !important;
  font-family: "Win98Mono", "Monocraft", monospace !important;
  font-size: 15px !important;
  line-height: 18px !important;
  font-weight: 400 !important;
  pointer-events: none !important;
}
#win98-spotify-titlebar .win98-spotify-btn.close:hover {
  background-color: #7a0d0d !important;
}
#win98-spotify-titlebar .win98-spotify-btn.close:hover span {
  color: #ffffff !important;
}
`;

  function isTransport(value) {
    return Boolean(value) && typeof value.callSingle === "function";
  }

  function transportFrom(value) {
    if (!value || typeof value !== "object") return null;
    try {
      if (isTransport(value)) return value;
      if (isTransport(value.transport)) return value.transport;
      if (isTransport(value._updateUiClient?.transport)) return value._updateUiClient.transport;
      if (isTransport(value._client?.transport)) return value._client.transport;
      if (isTransport(value._transport)) return value._transport;
    } catch (e) {}
    return null;
  }

  function getTransport() {
    try {
      const platform = Spicetify?.Platform;
      if (!platform) return null;

      const direct = [
        platform.ControlMessageAPI,
        platform.NativeAPI,
        platform.ExposedPlatform,
        platform.PlatformData,
        platform.EsperantoTransport,
        platform.Transport,
      ];
      for (const item of direct) {
        const found = transportFrom(item);
        if (found) return found;
      }

      for (const key of Object.keys(platform)) {
        try {
          const found = transportFrom(platform[key]);
          if (found) return found;
        } catch (e) {}
      }

      const map = platform.Registry?._map;
      if (map && typeof map.keys === "function") {
        for (const key of map.keys()) {
          try {
            const found = transportFrom(platform.Registry.resolve(key));
            if (found) return found;
          } catch (e) {}
        }
      }

      for (const name of ["EsperantoTransport", "Transport"]) {
        const found = transportFrom(platform.Registry?.resolve?.(name));
        if (found) return found;
      }
    } catch (e) {}
    return null;
  }

  function callWindowState(method, payload) {
    const transport = getTransport();
    if (!transport) {
      return false;
    }
    try {
      const result = transport.callSingle({
        service: WINDOW_STATE_SERVICE,
        method,
        payload,
      });
      if (result && typeof result.catch === "function") {
        result.catch(() => {});
      }
      return true;
    } catch (e) {
      return false;
    }
  }

  function isWindowMaximized() {
    return (
      window.outerWidth >= window.screen.availWidth - 10 &&
      window.outerHeight >= window.screen.availHeight - 10
    );
  }

  function updateMaxButton() {
    const bar = document.getElementById(BAR_ID);
    if (!bar) return;
    const btn = bar.querySelector(".win98-spotify-btn.max");
    if (!btn) return;
    const maximized = isWindowMaximized();
    btn.classList.toggle("restore", maximized);
    const title = maximized ? "Восстановить" : "Развернуть";
    btn.setAttribute("aria-label", title);
    btn.setAttribute("title", title);
  }

  function minimizeWindow() {
    if (!callWindowState("SetWindowState", new Uint8Array([8, 3]))) {
      const native = Spicetify?.Platform?.NativeAPI;
      if (native?.minimizeWindow) native.minimizeWindow();
      else if (native?.minimize) native.minimize();
    }
  }

  function toggleMaximize() {
    const maximized = isWindowMaximized();
    if (!callWindowState("SetWindowState", new Uint8Array([8, maximized ? 1 : 2]))) {
      const native = Spicetify?.Platform?.NativeAPI;
      if (native?.toggleMaximize) {
        native.toggleMaximize();
      } else if (maximized) {
        if (native?.restoreWindow) native.restoreWindow();
        else if (native?.unmaximize) native.unmaximize();
      } else if (native?.maximizeWindow) {
        native.maximizeWindow();
      } else if (native?.maximize) {
        native.maximize();
      } else {
        try {
          window.moveTo(0, 0);
          window.resizeTo(window.screen.availWidth, window.screen.availHeight);
        } catch (e) {}
      }
    }
    setTimeout(updateMaxButton, 120);
  }

  function closeWindow() {
    if (!callWindowState("CloseWindow", new Uint8Array(0))) {
      try {
        const lifecycle = Spicetify?.Platform?.LifecycleAPI;
        if (lifecycle?.shutdown) {
          Promise.resolve(lifecycle.shutdown()).catch(() => window.close());
        } else if (Spicetify?.CosmosAsync?.post) {
          Spicetify.CosmosAsync.post("sp://desktop/v1/shutdown", {}).catch(() => window.close());
        } else {
          window.close();
        }
      } catch (e) {
        window.close();
      }
    }
  }

  function injectStyle() {
    if (!document.head) return;
    let style = document.getElementById(STYLE_ID);
    if (!style) {
      style = document.createElement("style");
      style.id = STYLE_ID;
      style.type = "text/css";
      document.head.appendChild(style);
    }
    const css = FONT_FACE + CHROME_CSS;
    if (style.textContent !== css) {
      style.textContent = css;
    }
  }

  function enhanceShadowRoot(root) {
    if (!root) return;
    try {
      if (!root.querySelector("style[data-win98-spotify]")) {
        const style = document.createElement("style");
        style.setAttribute("data-win98-spotify", "1");
        style.textContent = `
@font-face {
  font-family: "Win98Mono";
  src: local("Monocraft"), local("Monocraft Regular"), local("Monocraft-Regular"),
       local("Monocraft No Ligatures"), local("Monocraft Nerd Font"),
       local("Monocraft NL"), local("Monocraft-Light");
  font-weight: 100 900;
  font-style: normal;
}
*, *::before, *::after {
  font-family: "Win98Mono", "Monocraft", monospace !important;
}
`;
        root.appendChild(style);
      }
    } catch (e) {}
  }

  function scanShadowRoots(node) {
    if (!node) return;
    if (node.nodeType === Node.ELEMENT_NODE && node.shadowRoot) {
      enhanceShadowRoot(node.shadowRoot);
      scanShadowRoots(node.shadowRoot);
    }
    if (node.nodeType === Node.ELEMENT_NODE || node.nodeType === Node.DOCUMENT_FRAGMENT_NODE) {
      for (let child = node.firstElementChild; child; child = child.nextElementSibling) {
        scanShadowRoots(child);
      }
    }
  }

  function patchAttachShadow() {
    if (window.__win98SpotifyShadowPatched || !window.Element) return;
    const original = Element.prototype.attachShadow;
    if (typeof original !== "function") return;
    window.__win98SpotifyShadowPatched = true;
    Element.prototype.attachShadow = function (init) {
      const root = original.call(this, init);
      try {
        enhanceShadowRoot(root);
      } catch (e) {}
      return root;
    };
  }

  function ensureTitlebar() {
    if (!document.body) return;
    injectStyle();
    let bar = document.getElementById(BAR_ID);
    if (!bar) {
      bar = document.createElement("div");
      bar.id = BAR_ID;
      bar.setAttribute("role", "presentation");
      bar.innerHTML =
        '<div class="win98-spotify-title">Spotify</div>' +
        '<div class="win98-spotify-buttons">' +
        '<button type="button" class="win98-spotify-btn min" aria-label="Свернуть" title="Свернуть"></button>' +
        '<button type="button" class="win98-spotify-btn max" aria-label="Развернуть" title="Развернуть"></button>' +
        '<button type="button" class="win98-spotify-btn close" aria-label="Закрыть" title="Закрыть"><span>x</span></button>' +
        "</div>";
      bar.querySelector(".min").addEventListener("click", (e) => {
        e.preventDefault();
        e.stopPropagation();
        minimizeWindow();
      });
      bar.querySelector(".max").addEventListener("click", (e) => {
        e.preventDefault();
        e.stopPropagation();
        toggleMaximize();
      });
      bar.querySelector(".close").addEventListener("click", (e) => {
        e.preventDefault();
        e.stopPropagation();
        closeWindow();
      });
      document.body.appendChild(bar);
      updateMaxButton();
    }
    scanShadowRoots(document.body);
  }

  function start() {
    patchAttachShadow();
    ensureTitlebar();
    window.addEventListener("resize", updateMaxButton);
    const observer = new MutationObserver((mutations) => {
      if (!document.getElementById(BAR_ID) || !document.getElementById(STYLE_ID)) {
        ensureTitlebar();
      }
      for (const mutation of mutations) {
        for (const added of mutation.addedNodes) {
          if (added.nodeType === Node.ELEMENT_NODE) scanShadowRoots(added);
        }
      }
    });
    if (document.body) {
      observer.observe(document.body, { childList: true, subtree: true });
    }
    setTimeout(ensureTitlebar, 500);
    setTimeout(ensureTitlebar, 2000);
    setTimeout(ensureTitlebar, 5000);
  }

  patchAttachShadow();

  if (document.readyState === "loading") {
    document.addEventListener("DOMContentLoaded", start, { once: true });
  } else {
    start();
  }
})();
