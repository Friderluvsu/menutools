/// Touchpad page served to the phone. Self-contained: no external requests, so the token never leaks.
enum RemoteMousePage {
    static let html = #"""
        <!doctype html>
        <html lang="en"><head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1,user-scalable=no,viewport-fit=cover">
        <meta name="apple-mobile-web-app-capable" content="yes">
        <meta name="theme-color" content="#151515">
        <title>MenuTools Mouse</title>
        <style>
        *{box-sizing:border-box;-webkit-user-select:none;user-select:none;-webkit-touch-callout:none;-webkit-tap-highlight-color:transparent}
        html,body{margin:0;height:100%;background:#151515;color:#bbb;font:13px -apple-system,system-ui,sans-serif;overflow:hidden;overscroll-behavior:none}
        body{display:flex;flex-direction:column;height:100dvh;padding:env(safe-area-inset-top) 10px calc(env(safe-area-inset-bottom) + 10px)}
        header{display:flex;align-items:center;gap:10px;padding:10px 2px}
        #dot{width:9px;height:9px;border-radius:50%;background:#a33}
        #dot.on{background:#3c6}
        header input{flex:1;accent-color:#888}
        #pad{flex:1;border-radius:18px;background:#202020;touch-action:none;display:flex;align-items:center;justify-content:center;color:#444;text-align:center;line-height:1.6}
        #pad.drag{background:#262a26}
        .bar{display:flex;gap:10px;margin-top:10px;height:64px}
        .bar button{flex:1;border:0;border-radius:14px;background:#2a2a2a;color:#ccc;font:600 15px -apple-system,system-ui;touch-action:none}
        .bar button.down{background:#3a3a3a}
        </style></head><body>
        <header><div id="dot"></div><span>Speed</span><input id="speed" type="range" min="0.5" max="4" step="0.1"></header>
        <div id="pad">1 finger: move · tap: click<br>2 fingers: scroll · tap: right click<br>double tap + move: drag</div>
        <div class="bar"><button id="l">L</button><button id="r">R</button></div>
        <script>
        const tok = location.pathname.split('/')[1];
        const url = (location.protocol === 'https:' ? 'wss://' : 'ws://') + location.host + '/' + tok + '/ws';
        const dot = document.getElementById('dot'), pad = document.getElementById('pad'), speed = document.getElementById('speed');
        let ws;
        function connect() {
          ws = new WebSocket(url);
          ws.onopen = () => dot.className = 'on';
          ws.onclose = () => { dot.className = ''; setTimeout(connect, 1000); };
        }
        connect();
        document.addEventListener('visibilitychange', () => { if (!document.hidden && ws.readyState > 1) connect(); });
        const send = s => { if (ws && ws.readyState === 1) ws.send(s); };

        try { speed.value = localStorage.getItem('speed') || 1.6; } catch (e) { speed.value = 1.6; }
        speed.oninput = () => { try { localStorage.setItem('speed', speed.value); } catch (e) {} };

        // Coalesce moves and scrolls into one message per frame.
        const acc = { mx: 0, my: 0, sx: 0, sy: 0 };
        let raf = 0;
        function flush() {
          raf = 0;
          if (acc.mx || acc.my) { send('m ' + acc.mx.toFixed(1) + ' ' + acc.my.toFixed(1)); acc.mx = acc.my = 0; }
          const sx = Math.round(acc.sx), sy = Math.round(acc.sy);
          if (sx || sy) { send('s ' + sx + ' ' + sy); acc.sx -= sx; acc.sy -= sy; }
        }
        const schedule = () => { if (!raf) raf = requestAnimationFrame(flush); };

        const last = {};
        let start = 0, moved = 0, maxTouches = 0, lastTapEnd = 0, armed = false, dragging = false;
        pad.addEventListener('touchstart', e => {
          e.preventDefault();
          for (const t of e.changedTouches) last[t.identifier] = { x: t.clientX, y: t.clientY };
          if (e.touches.length === e.changedTouches.length) {
            start = performance.now(); moved = 0; maxTouches = 0;
            armed = e.touches.length === 1 && start - lastTapEnd < 300;
          }
          maxTouches = Math.max(maxTouches, e.touches.length);
        }, { passive: false });

        pad.addEventListener('touchmove', e => {
          e.preventDefault();
          let dx = 0, dy = 0, n = 0;
          for (const t of e.changedTouches) {
            const p = last[t.identifier]; if (!p) continue;
            dx += t.clientX - p.x; dy += t.clientY - p.y; n++;
            p.x = t.clientX; p.y = t.clientY;
          }
          if (!n) return;
          dx /= n; dy /= n;
          moved += Math.abs(dx) + Math.abs(dy);
          if (e.touches.length >= 2) { acc.sx += dx * 2; acc.sy += dy * 2; schedule(); return; }
          if (armed && !dragging) {
            if (moved < 8) return;
            dragging = true; pad.classList.add('drag'); send('d');
          }
          const v = Math.hypot(dx, dy), gain = speed.value * (1 + Math.min(v, 40) * 0.07);
          acc.mx += dx * gain; acc.my += dy * gain; schedule();
        }, { passive: false });

        function touchEnd(e) {
          e.preventDefault();
          for (const t of e.changedTouches) delete last[t.identifier];
          if (e.touches.length) return;
          const tap = performance.now() - start < 250 && moved < 8;
          lastTapEnd = 0;
          if (dragging) { flush(); send('u'); dragging = false; pad.classList.remove('drag'); }
          else if (tap && maxTouches >= 2) send('c r');
          else if (tap) { send('c l'); lastTapEnd = performance.now(); }
          armed = false;
        }
        pad.addEventListener('touchend', touchEnd, { passive: false });
        pad.addEventListener('touchcancel', touchEnd, { passive: false });

        // L holds the button (drag with the other finger), R clicks.
        const l = document.getElementById('l'), r = document.getElementById('r');
        l.addEventListener('pointerdown', e => { e.preventDefault(); l.classList.add('down'); send('d'); });
        for (const ev of ['pointerup', 'pointercancel']) l.addEventListener(ev, () => { l.classList.remove('down'); send('u'); });
        r.addEventListener('pointerdown', e => { e.preventDefault(); send('c r'); });
        </script></body></html>
        """#
}
