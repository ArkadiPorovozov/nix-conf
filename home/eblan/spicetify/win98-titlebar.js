// Win98Dark titlebar + forced Monocraft font for Spotify (Spicetify extension).
// Adds a 26px Win98-style title strip above Spotify's UI with working
// minimize/maximize/close buttons and keeps Monocraft applied even if
// user.css fonts are overridden by Spotify's own stylesheets.
//
// Вся визуальная часть заголовка лежит в user.css: инлайновый <style> может
// блокироваться CSP Spotify, а внешний user.css загружается всегда.
// (user.css также рисует body::before как аварийную серую полосу, пока DOM
// заголовка ещё не добавлен.)
(function Win98SpotifyChrome() {
  "use strict";

  const BAR_ID = "win98-spotify-titlebar";
  const WINDOW_STATE_SERVICE = "spotify.desktop.window_state_esperanto.proto.DesktopWindowState";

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
      const platform = globalThis.Spicetify?.Platform;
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
      const native = globalThis.Spicetify?.Platform?.NativeAPI;
      if (native?.minimizeWindow) native.minimizeWindow();
      else if (native?.minimize) native.minimize();
    }
  }

  function toggleMaximize() {
    const maximized = isWindowMaximized();
    if (!callWindowState("SetWindowState", new Uint8Array([8, maximized ? 1 : 2]))) {
      const native = globalThis.Spicetify?.Platform?.NativeAPI;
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
        const lifecycle = globalThis.Spicetify?.Platform?.LifecycleAPI;
        if (lifecycle?.shutdown) {
          Promise.resolve(lifecycle.shutdown()).catch(() => window.close());
        } else if (globalThis.Spicetify?.CosmosAsync?.post) {
          globalThis.Spicetify.CosmosAsync.post("sp://desktop/v1/shutdown", {}).catch(() => window.close());
        } else {
          window.close();
        }
      } catch (e) {
        window.close();
      }
    }
  }

  function shadowCss() {
    return `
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
  }

  let shadowSheet = null;
  let shadowSheetTried = false;

  function getShadowSheet() {
    if (shadowSheetTried) return shadowSheet;
    shadowSheetTried = true;
    try {
      if (typeof CSSStyleSheet === "function") {
        const sheet = new CSSStyleSheet();
        sheet.replaceSync(shadowCss());
        shadowSheet = sheet;
      }
    } catch (e) {
      shadowSheet = null;
    }
    return shadowSheet;
  }

  function enhanceShadowRoot(root) {
    if (!root) return;
    try {
      const sheet = getShadowSheet();
      if (sheet && root.adoptedStyleSheets) {
        if (!root.adoptedStyleSheets.includes(sheet)) {
          root.adoptedStyleSheets = [...root.adoptedStyleSheets, sheet];
        }
        return;
      }
      if (!root.querySelector("style[data-win98-spotify]")) {
        const style = document.createElement("style");
        style.setAttribute("data-win98-spotify", "1");
        style.textContent = shadowCss();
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
      if (!document.getElementById(BAR_ID)) {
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
    setInterval(() => {
      if (!document.getElementById(BAR_ID)) ensureTitlebar();
    }, 1500);
  }

  patchAttachShadow();

  if (document.readyState === "loading") {
    document.addEventListener("DOMContentLoaded", start, { once: true });
  } else {
    start();
  }
})();
