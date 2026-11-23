import { createRuntime } from '/shared/js/runtime.js';
import { createTranslator } from '/shared/js/i18n.js';
import ru from './i18n/ru.js';
import { guideToSafari } from './safari.js';

/**
 * Shared page shell: API client (live or mock), translator, header state.
 */
export function boot() {
  const { api, mock } = createRuntime();
  const t = createTranslator(ru);
  // A visitor never sees a script's own message («Cannot read properties…»): a failure without
  // an API code is ours, said plainly; the details stay in the console.
  const apiError = t.error;
  t.error = (error) => {
    if (error?.code) return apiError(error);
    console.error(error);
    return t('errors.INTERNAL');
  };

  document.querySelectorAll('[data-year]').forEach((node) => { node.textContent = new Date().getFullYear(); });

  const path = location.pathname.replace(/\/$/, '/index.html');
  document.querySelectorAll('.site-nav a').forEach((link) => {
    if (new URL(link.href).pathname === path) link.setAttribute('aria-current', 'page');
  });

  setupHeader();
  if (!mock) showAccountInHeader(api);
  guideToSafari();

  if (mock) {
    const badge = document.createElement('p');
    badge.className = 'demo-badge';
    badge.textContent = t('common.demoData');
    document.body.append(badge);
  }

  return { api, t, mock };
}

/**
 * Header behaviour on every page: the solid state once the page scrolls (the homepage header
 * starts transparent on the blue field) and the phone menu.
 */
function setupHeader() {
  const header = document.querySelector('[data-site-header]');
  if (!header) return;
  const toggle = header.querySelector('.menu-toggle');

  const onScroll = () => header.classList.toggle('is-scrolled', window.scrollY > 24);
  onScroll();
  window.addEventListener('scroll', onScroll, { passive: true });

  const setOpen = (open) => {
    header.classList.toggle('is-open', open);
    toggle.setAttribute('aria-expanded', String(open));
    toggle.setAttribute('aria-label', open ? 'Закрыть меню' : 'Открыть меню');
  };
  toggle?.addEventListener('click', () => setOpen(!header.classList.contains('is-open')));
  header.querySelectorAll('.site-nav a').forEach((link) => link.addEventListener('click', () => setOpen(false)));
  document.addEventListener('keydown', (event) => {
    if (event.key === 'Escape' && header.classList.contains('is-open')) {
      setOpen(false);
      toggle.focus();
    }
  });
}

const ACCOUNT_KEY = 'ruas.header-account';
const ACCOUNT_TTL_MS = 5 * 60 * 1000;

/** Forgets the header's signed-in state (call on sign-out). */
export function forgetHeaderAccount() {
  try { sessionStorage.removeItem(ACCOUNT_KEY); } catch { /* storage blocked */ }
}

/**
 * The header shows «Войти» / «Начать» to guests; a signed-in customer gets «Аккаунт» and
 * «Мои устройства» instead. A positive answer is remembered for a few minutes in this tab so
 * every page does not ask the server again; guests are asked each time (a sign-in elsewhere
 * then shows up at once).
 */
async function showAccountInHeader(api) {
  const header = document.querySelector('[data-site-header]');
  if (!header) return;
  let signedIn = false;
  try {
    const cached = JSON.parse(sessionStorage.getItem(ACCOUNT_KEY) ?? 'null');
    signedIn = Boolean(cached && Date.now() - cached.at < ACCOUNT_TTL_MS);
  } catch { /* storage blocked */ }
  if (!signedIn) {
    try {
      await api.get('/auth/me');
      signedIn = true;
      try { sessionStorage.setItem(ACCOUNT_KEY, JSON.stringify({ at: Date.now() })); } catch { /* storage blocked */ }
    } catch {
      return; // a guest (or offline): keep «Войти»
    }
  }
  const login = header.querySelector('.site-header__login');
  if (login) {
    login.textContent = 'Аккаунт';
    login.href = '/account.html';
  }
  const menuAccount = header.querySelector('.site-nav__account');
  if (menuAccount) menuAccount.textContent = 'Аккаунт';
  const start = header.querySelector('.site-header__actions .btn--primary');
  if (start) {
    // On a phone the header has room for an icon, not for «Мои устройства» next to the menu.
    start.innerHTML = '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><rect x="6" y="2.5" width="12" height="19" rx="3"/><path d="M10.5 18.5h3"/></svg><span class="site-header__label">Мои устройства</span>';
    start.setAttribute('aria-label', 'Мои устройства');
    start.href = '/devices.html';
  }
  header.classList.add('is-signed-in');
}

/**
 * Signed-in pages are closed until a website sign-up confirms its email: send the
 * visitor to the code page, returning here afterwards. Returns true when it redirected.
 */
export function redirectUnverified({ user = null, stage = null } = {}) {
  if (user?.email_verified !== false && stage !== 'email_verification_required') return false;
  const next = `${location.pathname}${location.search}${location.hash}`;
  location.replace(`/verify-email.html?next=${encodeURIComponent(next)}`);
  return true;
}

/**
 * Renders an error notice with a retry button and the request ID for support.
 */
export function renderError(container, t, error, onRetry) {
  container.replaceChildren();
  const notice = document.createElement('div');
  notice.className = 'notice notice--error';
  notice.setAttribute('role', 'alert');

  const text = document.createElement('p');
  text.textContent = t.error(error);
  notice.append(text);

  // The request code only helps support with a failure nobody can fix by themselves; for a
  // known problem the message already says what to do.
  const unexpected = !error?.code || ['INTERNAL', 'SERVICE_UNAVAILABLE'].includes(error.code) || !t.has(`errors.${error.code}`);
  if (error?.requestId && unexpected) {
    const id = document.createElement('p');
    id.className = 'request-id';
    id.textContent = t('common.requestId', { id: error.requestId });
    notice.append(id);
  }

  if (onRetry) {
    const retry = document.createElement('button');
    retry.type = 'button';
    retry.className = 'secondary-button';
    retry.textContent = t('common.retry');
    retry.addEventListener('click', onRetry);
    notice.append(retry);
  }

  container.append(notice);
}

export function renderLoading(container, t) {
  container.replaceChildren();
  const line = document.createElement('p');
  line.className = 'loading-line';
  line.innerHTML = '<span class="status-pulse" aria-hidden="true"></span>';
  line.append(t('common.loading'));
  container.append(line);
}

/**
 * Title, text and optional action link for a /storefront/status stage.
 * With `next`, a sign-in link returns the user to that path afterwards.
 */
export function renderStage(container, t, stage, { tone = 'notice', next = null, reason = null } = {}) {
  container.replaceChildren();
  const block = document.createElement('div');
  block.className = tone;

  const title = document.createElement('b');
  title.textContent = t(`status.${stage}.title`);
  const text = document.createElement('p');
  // A blocking reason explains the stage more precisely than the generic text.
  text.textContent = reason && t.has(`blocking.${reason}`) ? t(`blocking.${reason}`) : t(`status.${stage}.text`);
  block.append(title, text);

  if (t.has(`status.${stage}.action`)) {
    const link = document.createElement('a');
    const href = t(`status.${stage}.href`);
    link.href = next && href === '/login.html' ? `${href}?next=${encodeURIComponent(next)}` : href;
    link.textContent = t(`status.${stage}.action`);
    link.className = 'btn btn--primary btn--small notice__action';
    block.append(link);
  }
  // A guest may have no account yet: the way to create one sits right under «Войти».
  if (stage === 'signed_out') {
    const links = document.createElement('p');
    links.className = 'notice__links';
    const register = document.createElement('a');
    register.className = 'text-link';
    register.href = next ? `/register.html?next=${encodeURIComponent(next)}` : '/register.html';
    register.textContent = 'Создать аккаунт';
    links.append('Нет аккаунта? ', register);
    block.append(links);
  }

  container.append(block);
}

const dateFormat = new Intl.DateTimeFormat('ru-RU', { dateStyle: 'long' });

/**
 * Device card from a /storefront/status or /devices/me device summary.
 */
export function renderDevice(t, device) {
  const list = document.createElement('dl');
  list.className = 'profile-list';
  const status = device.registration ? device.registration.status : 'none';
  const rows = [
    [t('device.model'), `${t(`device.family.${device.family}`)}${device.product ? ` (${device.product})` : ''}`],
    [t('device.identifier'), device.udid_hint],
    [t('device.ios'), device.os_version ?? '—'],
    [t('device.enrolledAt'), device.enrolled_at ? dateFormat.format(new Date(device.enrolled_at)) : '—'],
    [t('device.registration'), t(`device.status.${status}`)],
  ];
  for (const [label, value] of rows) {
    const item = document.createElement('div');
    const term = document.createElement('dt');
    term.textContent = label;
    const detail = document.createElement('dd');
    detail.textContent = value;
    item.append(term, detail);
    list.append(item);
  }
  return list;
}
