import { boot, redirectUnverified, renderDevice, renderError, renderLoading, renderStage } from '../app.js';
import { bindForm } from '../forms.js';
import { isIos, isSafari, safariPrompt } from '../safari.js';
import { rememberDevice } from '/shared/js/api-client.js';

const { api, t } = boot();
const STAGE_TO_STEP = {
  signed_out: 0,
  activation_required: 0,
  device_required: 1,
  device_pending: 2,
  storefront_ready: 3,
  storefront_installed: 4,
};
const POLL_MIN_MS = 3000;
const POLL_MAX_MS = 30000;

const progressItems = [...document.querySelectorAll('.setup-progress li')];
const stepCount = document.querySelector('#step-count');
const stepTitle = document.querySelector('#step-title');
const stageState = document.querySelector('#stage-state');
const params = new URLSearchParams(location.search);
let pollDelay = POLL_MIN_MS;
let pollTimer = null;

const ua = navigator.userAgent;

function renderProgress(step) {
  const total = progressItems.length;
  progressItems.forEach((item, index) => {
    item.classList.toggle('is-current', index === step);
    item.classList.toggle('is-complete', index < step);
    item.toggleAttribute('aria-current', index === step);
  });
  const current = Math.min(step, total - 1);
  stepCount.textContent = t('activate.stepCount', { current: current + 1, total });
  stepTitle.textContent = progressItems[current].querySelector('small').textContent;
}

function renderEnvironmentChecks() {
  const isIphone = /iPhone/.test(ua);
  const device = document.querySelector('#check-device');
  device.textContent = isIphone ? t('activate.checks.iphone') : isIos ? t('activate.checks.ipad') : t('activate.checks.other');
  device.className = isIos ? 'is-ok' : 'is-warn';

  const browser = document.querySelector('#check-browser');
  browser.textContent = isSafari ? t('activate.checks.safari') : t('activate.checks.otherBrowser');
  browser.className = isSafari ? 'is-ok' : 'is-warn';
}

function paragraph(text, className) {
  const node = document.createElement('p');
  if (className) node.className = className;
  node.textContent = text;
  return node;
}

/** One-off message after iOS sends the user back from the profile flow. */
function renderReturnNotice() {
  const error = params.get('enrollment_error');
  // iOS opens this page in Safari on the iPhone that just enrolled: remember it is this one.
  if (params.get('enrolled')) rememberDevice(params.get('enrolled'));
  if (!error && !params.get('enrolled')) return null;

  const notice = document.createElement('div');
  notice.className = error ? 'notice notice--error' : 'notice notice--ok';
  notice.setAttribute('role', error ? 'alert' : 'status');
  notice.append(paragraph(error ? (t.has(`enrollmentErrors.${error}`) ? t(`enrollmentErrors.${error}`) : t('errors.INTERNAL')) : t('activate.enrolled')));
  return notice;
}

function renderActivationForm() {
  const form = document.createElement('form');
  form.className = 'form activation-form';
  form.noValidate = true;
  form.innerHTML = `
    <div class="form-status"></div>
    <div class="field">
      <label for="activation-code"></label>
      <input id="activation-code" name="code" type="text" autocomplete="off" autocapitalize="characters" spellcheck="false"
        maxlength="32" aria-describedby="activation-code-hint" required>
      <p class="field-hint" id="activation-code-hint"></p>
    </div>
    <fieldset class="device-choice" hidden>
      <legend>Для какого iPhone этот код?</legend>
      <div class="device-choice__list"></div>
    </fieldset>
    <button class="primary-button" type="submit"><span></span> <span aria-hidden="true">→</span></button>
    <p class="form-footer">Нет кода? <a href="/buy.html#pricing">Купить доступ</a> — после оплаты на сайте доступ включится сам, код вводить не нужно.</p>`;
  form.querySelector('label').textContent = t('activate.codeLabel');
  form.querySelector('input').placeholder = t('activate.codePlaceholder');
  form.querySelector('.field-hint').textContent = t('activate.codeHint');
  form.querySelector('button span').textContent = t('activate.codeSubmit');

  bindForm(form, t, {
    submit: async (data) => {
      // Several iPhones on the account: the code goes onto the one picked (or a new one).
      const target = data.get('target');
      const body = { code: data.get('code') };
      if (target === 'new') body.new_device = true;
      else if (target) body.device_id = target;
      try {
        return await api.post('/activation/redeem', body, { idempotencyKey: `redeem-${crypto.randomUUID?.() ?? Date.now()}` });
      } catch (error) {
        if (error?.code === 'DEVICE_TARGET_REQUIRED') await showDeviceChoice(form);
        throw error;
      }
    },
    onSuccess: load,
    // An iPhone is on the account already: not an error, a question — extend it or a new one?
    // The code is not spent until the answer is sent.
    onError: (error) => {
      if (error?.code !== 'DEVICE_TARGET_REQUIRED') return false;
      form.querySelector('.form-status')?.replaceChildren(paragraph('Выберите iPhone, для которого этот код, и нажмите кнопку ещё раз.', 'notice'));
      return true;
    },
  });

  stageState.append(form);
}

/** The account's iPhones as radio buttons, plus «a new iPhone», for a code that needs a target. */
async function showDeviceChoice(form) {
  const field = form.querySelector('.device-choice');
  const list = field.querySelector('.device-choice__list');
  const { data: devices } = await api.get('/devices/me');
  list.replaceChildren(...devices.map((device) => choice(device.id,
    `${device.model ?? 'iPhone'}${device.connected ? ` ••${(device.udid_hint ?? '').slice(-4)}` : ' (ещё не подключён)'}`,
    device.access.active ? (device.access.unlimited ? 'бессрочно' : `до ${new Date(device.access.ends_at).toLocaleDateString('ru-RU')}`) : 'доступ закончился')),
  choice('new', '➕ Новый iPhone', 'добавить в аккаунт ещё одно устройство'));
  // An answer is required before the code is sent again.
  list.querySelector('input')?.setAttribute('required', '');
  field.hidden = false;
}

function choice(value, title, note) {
  const label = document.createElement('label');
  label.className = 'plan-option plan-option--reg';
  const input = document.createElement('input');
  input.type = 'radio';
  input.name = 'target';
  input.value = value;
  const name = document.createElement('b');
  name.textContent = title;
  const small = document.createElement('small');
  small.textContent = note;
  label.append(input, name, small);
  return label;
}

/** Profile download on an iPhone/iPad in Safari; instructions everywhere else. */
function renderEnrollment() {
  const block = document.createElement('div');
  block.className = 'enrollment-steps';

  if (!isIos) {
    block.append(paragraph(t('activate.openOnIphone'), 'notice'));
    stageState.append(block);
    return;
  }
  if (!isSafari) {
    const prompt = safariPrompt({
      title: 'Профиль устанавливается только в Safari',
      text: 'Нажмите кнопку — эта страница откроется в Safari. Войдите там в аккаунт, если сайт попросит, и нажмите «Установить профиль».',
    });
    prompt.classList.add('notice');
    block.append(prompt);
    stageState.append(block);
    return;
  }

  const steps = document.createElement('ol');
  for (const step of t.list('activate.profileSteps')) {
    const item = document.createElement('li');
    item.textContent = step;
    steps.append(item);
  }
  const download = document.createElement('a');
  download.className = 'primary-button';
  download.href = '/api/v1/devices/enrollment-profile';
  download.textContent = t('activate.installProfile');

  block.append(steps, download, paragraph(t('activate.profileNote'), 'field-hint'));
  stageState.append(block);
}

function schedulePoll() {
  clearTimeout(pollTimer);
  pollTimer = setTimeout(() => {
    if (document.hidden) {
      schedulePoll();
      return;
    }
    load({ quiet: true });
  }, pollDelay);
  pollDelay = Math.min(pollDelay * 2, POLL_MAX_MS);
}

async function load({ quiet = false } = {}) {
  if (!quiet) renderLoading(stageState, t);
  try {
    const { data } = await api.get('/storefront/status');
    if (redirectUnverified({ stage: data.stage })) return;
    renderProgress(STAGE_TO_STEP[data.stage] ?? 0);
    renderStage(stageState, t, data.stage, {
      tone: data.stage === 'blocked' ? 'notice notice--error' : 'notice',
      next: location.pathname + location.search,
      reason: data.blocking_reason,
    });

    const returnNotice = renderReturnNotice();
    if (returnNotice) stageState.prepend(returnNotice);

    if (data.device && data.stage !== 'device_required') {
      stageState.append(renderDevice(t, data.device));
    }

    if (data.stage === 'activation_required') renderActivationForm();
    if (data.stage === 'device_required') renderEnrollment();
    if (data.stage === 'device_pending') {
      stageState.append(paragraph(t('activate.pendingPolling'), 'field-hint'));
      schedulePoll();
    } else {
      pollDelay = POLL_MIN_MS;
    }
  } catch (error) {
    if (quiet) {
      schedulePoll();
      return;
    }
    renderError(stageState, t, error, () => load());
  }
}

renderEnvironmentChecks();
load();
