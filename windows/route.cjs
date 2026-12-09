'use strict';

// No implicit Windows URL, shell, process, registry, file, or network transport.
// A trusted, Windows-verified adapter can be wired in by the main process later.
const path = require('node:path').win32;
const { randomUUID } = require('node:crypto');
const UUID = /^[a-f\d]{8}(?:-[a-f\d]{4}){3}-[a-f\d]{12}$/i;
const TOKEN = /^[A-Za-z0-9._:-]{1,128}$/;
const TRANSPORT = 'windows-instance-bound';
const failures = Object.freeze({
  NOT_WINDOWS: '当前不是 Windows 环境。',
  UNAVAILABLE: '尚未核验 Windows 版 WorkBuddy 的实例级跳转，不会打开其他实例。',
  INVALID_TARGET: '会话或数据目录无法安全核对。',
  SESSION_UNVERIFIED: '无法确认该会话仍在此 WorkBuddy 数据目录。',
  INSTANCE_UNVERIFIED: '不能确认唯一的 WorkBuddy 实例，不会打开其他实例。',
  BUSY: '此实例已有会话跳转请求。',
  NOT_CONFIRMED: '未确认打开目标会话；没有尝试其他实例。',
  TIMEOUT: '未在规定时间内收到目标实例确认；没有尝试其他实例。'
});
function fail(code) {
  return { ok: false, code, message: failures[code] };
}

function localRoot(value) {
  if (typeof value !== 'string' || value.length > 32767 ||
      !/^[A-Za-z]:[\\\/]/.test(value) || /[\u0000-\u001f]/.test(value)) return null;
  const components = value.slice(3).split(/[\\/]/);
  if (components.at(-1) === '') components.pop();
  if (!components.length || components.some(part => !part ||
      /[<>:"|?*]/.test(part) || /[. ]$/.test(part) ||
      /^(?:CON|PRN|AUX|NUL|(?:COM|LPT)[1-9¹²³])(?:\.|$)/i.test(part))) return null;
  // Retain component spelling. Case-sensitive Windows directories can exist.
  return value[0].toUpperCase() + ':\\' + components.join('\\');
}
function session(value) {
  return typeof value === 'string' && UUID.test(value) ? value.toLowerCase() : null;
}
function makeTarget(evidence, sourceRoot) {
  if (!evidence || !Array.isArray(evidence.instances) || evidence.instances.length !== 1) return null;
  const item = evidence.instances[0];
  if (!item || localRoot(item.root) !== sourceRoot || !Number.isSafeInteger(item.pid) ||
      item.pid < 2 || item.pid > 0xffffffff || !Number.isSafeInteger(item.processBornMs) ||
      item.processBornMs <= 0 || item.sameUser !== true || item.verifiedImage !== true ||
      item.ownsExactRoot !== true || item.exclusiveEndpoint !== true ||
      item.transport !== TRANSPORT || typeof item.endpointId !== 'string' || !TOKEN.test(item.endpointId)) return null;
  return Object.freeze({ root: sourceRoot, pid: item.pid, processBornMs: item.processBornMs, endpointId: item.endpointId, transport: TRANSPORT });
}

function createRouter({ platform = process.platform, adapter = null, timeoutMs = 4000 } = {}) {
  const budget = Number.isFinite(timeoutMs) ? Math.max(15, Math.min(10000, timeoutMs)) : 4000;
  const enabled = platform === 'win32' && adapter?.transport === TRANSPORT &&
    typeof adapter.probe === 'function' && typeof adapter.openExact === 'function';
  const active = new Set();
  return Object.freeze({
    capability() {
      return enabled ? { available: true } :
        { available: false, ...fail(platform === 'win32' ? 'UNAVAILABLE' : 'NOT_WINDOWS') };
    },
    async open(request) {
      if (platform !== 'win32') return fail('NOT_WINDOWS');
      if (!enabled) return fail('UNAVAILABLE');
      if (!request || typeof request !== 'object' || Array.isArray(request)) return fail('INVALID_TARGET');
      const sourceRoot = localRoot(request.sourceRoot);
      const sessionId = session(request.sessionId);
      if (!sourceRoot || !sessionId || !path.isAbsolute(sourceRoot)) return fail('INVALID_TARGET');
      const lock = sourceRoot.toLowerCase();
      if (active.has(lock)) return fail('BUSY');
      active.add(lock);
      const abort = new AbortController();
      let stop;
      // Expiry releases the caller, but does not release the per-root lock before the
      // adapter settles. An uncertain send must not be doubled by a second click.
      const deadline = new Promise(resolve => {
        stop = setTimeout(() => {
          resolve(fail('TIMEOUT'));
          abort.abort();
        }, budget);
      });
      const execute = async () => {
        try {
          const evidence = await adapter.probe({ sourceRoot, sessionId, signal: abort.signal });
          if (abort.signal.aborted) return fail('TIMEOUT');
          if (evidence?.activeSession !== true || session(evidence.sessionId) !== sessionId ||
              localRoot(evidence.sourceRoot) !== sourceRoot) return fail('SESSION_UNVERIFIED');
          const target = makeTarget(evidence, sourceRoot);
          if (!target) return fail('INSTANCE_UNVERIFIED');
          const nonce = randomUUID();
          const reply = await adapter.openExact({ target, sessionId, nonce, signal: abort.signal });
          if (abort.signal.aborted) return fail('TIMEOUT');
          if (reply?.opened !== true || reply.nonce !== nonce || reply.endpointId !== target.endpointId ||
              reply.pid !== target.pid || reply.processBornMs !== target.processBornMs ||
              localRoot(reply.sourceRoot) !== sourceRoot || session(reply.sessionId) !== sessionId) return fail('NOT_CONFIRMED');
          return { ok: true, code: 'OPENED' }; // success is silent
        } catch {
          return fail('NOT_CONFIRMED');
        } finally {
          active.delete(lock);
        }
      };
      try { return await Promise.race([deadline, execute()]); }
      finally { clearTimeout(stop); }
    }
  });
}

module.exports = Object.freeze({ createRouter, TRANSPORT });
