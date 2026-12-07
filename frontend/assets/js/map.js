// Leaflet + OpenStreetMap helpers (no API key). Pages must include /vendor/leaflet/leaflet.js + .css.
// To switch to Google Maps later, replace this module only.
/* global L */
import { icon } from './icons.js';

const DEFAULT_CENTER = [31.5204, 74.3587];

export function createMap(el, { center, zoom = 13 } = {}) {
  const map = L.map(el, { zoomControl: true, attributionControl: true }).setView(center || DEFAULT_CENTER, zoom);
  L.tileLayer('https://{s}.tile.openstreetmap.org/{z}/{x}/{y}.png', {
    maxZoom: 19,
    attribution: '&copy; OpenStreetMap',
  }).addTo(map);
  return map;
}

export const reducedMotion = () => matchMedia('(prefers-reduced-motion: reduce)').matches;

export function busIcon(stale = false) {
  return L.divIcon({
    className: 'bus-icon',
    html: `<div class="bus-marker ${stale ? 'stale' : ''}"><span class="bus-heading" hidden></span>${icon('bus-front', 17)}</div>`,
    iconSize: [36, 36],
    iconAnchor: [18, 18],
  });
}

const GLIDE_MS = 1500;
const MAX_GLIDE_M = 3000; // farther jumps (GPS gap, direction switch) snap instead of sliding across the map
const ease = (t) => (t < 0.5 ? 4 * t * t * t : 1 - (-2 * t + 2) ** 3 / 2);

/**
 * A bus marker that glides between GPS fixes with requestAnimationFrame and points a small
 * arrow in its direction of travel. Only the marker's own transform changes per frame, the
 * stale state flips a class instead of rebuilding the icon, and frames pause during zoom.
 * onMove(latlng) runs on every frame so a trail can follow the bus.
 */
export function busMover(map, { onMove } = {}) {
  let marker = null;
  let raf = 0;
  let angle = null;
  let zooming = false;
  let pos = null;

  map.on('zoomstart', () => (zooming = true));
  map.on('zoomend', () => {
    zooming = false;
    if (marker && pos) {
      marker.setLatLng(pos);
      onMove?.(pos);
    }
  });

  const place = (ll) => {
    pos = ll;
    if (zooming) return;
    marker.setLatLng(ll);
    onMove?.(ll);
  };

  const point = (from, to) => {
    const el = marker.getElement()?.querySelector('.bus-heading');
    if (!el) return;
    const dx = (to.lng - from.lng) * Math.cos((from.lat * Math.PI) / 180);
    const dy = to.lat - from.lat;
    const target = (Math.atan2(dx, dy) * 180) / Math.PI;
    // Turn the short way round (350° -> 10° is +20°, not -340°)
    angle = angle == null ? target : angle + ((((target - angle) % 360) + 540) % 360) - 180;
    el.hidden = false;
    el.style.transform = `rotate(${angle}deg)`;
  };

  return {
    get latLng() {
      return pos;
    },
    set(latlng, { stale = false } = {}) {
      const to = L.latLng(latlng);
      if (!marker) {
        marker = L.marker(to, { icon: busIcon(stale), zIndexOffset: 1000, keyboard: false }).addTo(map);
        pos = to;
        onMove?.(to);
        return;
      }
      marker.getElement()?.querySelector('.bus-marker')?.classList.toggle('stale', stale);
      const from = pos;
      const dist = map.distance(from, to);
      if (dist < 1) return;
      if (dist > 4) point(from, to);
      cancelAnimationFrame(raf);
      if (dist > MAX_GLIDE_M || document.hidden || reducedMotion()) return place(to);
      const t0 = performance.now();
      const step = (now) => {
        const k = Math.min(1, (now - t0) / GLIDE_MS);
        const e = ease(k);
        place(L.latLng(from.lat + (to.lat - from.lat) * e, from.lng + (to.lng - from.lng) * e));
        if (k < 1) raf = requestAnimationFrame(step);
      };
      raf = requestAnimationFrame(step);
    },
    remove() {
      cancelAnimationFrame(raf);
      marker?.remove();
      marker = null;
      pos = null;
      angle = null;
    },
  };
}

/** Current value of a CSS colour token, so map lines follow light/dark mode. */
export const token = (name) => getComputedStyle(document.documentElement).getPropertyValue(name).trim();

export function routeLine(map, path, opts = {}) {
  if (!path?.length) return null;
  return L.polyline(path, { color: token('--map-line'), weight: 4, opacity: 0.55, lineCap: 'round', lineJoin: 'round', ...opts }).addTo(map);
}

export function endpoints(map, path) {
  if (!path?.length) return [];
  const dot = (ll, label) => L.circleMarker(ll, { radius: 6, color: token('--map-line'), weight: 3, fillColor: token('--surface'), fillOpacity: 1 }).addTo(map).bindTooltip(label);
  return [dot(path[0], 'Start'), dot(path[path.length - 1], 'End')];
}

export function fit(map, layers, fallbackCenter) {
  const pts = [];
  for (const l of layers.filter(Boolean)) {
    if (l.getLatLngs) pts.push(...l.getLatLngs().flat(2));
    else if (l.getLatLng) pts.push(l.getLatLng());
  }
  if (pts.length > 1) map.fitBounds(L.latLngBounds(pts), { padding: [30, 30] });
  else if (pts.length === 1) map.setView(pts[0], 15);
  else if (fallbackCenter) map.setView(fallbackCenter, 13);
}
