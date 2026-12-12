import { execFile, spawn } from 'node:child_process';
import { promisify } from 'node:util';
import { createWriteStream, createReadStream } from 'node:fs';
import { mkdir, readdir, readFile, stat, unlink, writeFile, chmod } from 'node:fs/promises';
import { pipeline } from 'node:stream/promises';
import { Transform } from 'node:stream';
import os from 'node:os';
import path from 'node:path';
import { randomUUID } from 'node:crypto';

const execFileAsync = promisify(execFile);
const routeRoot = '/dsh-workspace-manager';
const apiRoot = `${routeRoot}/api/`;
const maxUploadBytes = 5 * 1024 * 1024 * 1024;
let importQueued = false;

function locations() {
  const home = process.env.DSH_HOME || path.join(os.homedir(), 'dsh-home');
  return {
    home,
    tool: process.env.DSH_WS_TOOL || path.join(os.homedir(), 'dsh-ubuntu-migrate', 'scripts', 'workspace.sh'),
    runner: process.env.DSH_WS_IMPORT_RUNNER || path.join(os.homedir(), 'dsh-ubuntu-migrate', 'scripts', 'workspace-ui-import.sh'),
    control: process.env.DSHCTL || path.join(os.homedir(), 'dshctl.sh'),
    exports: path.join(home, 'workspace-exports'),
    staging: path.join(home, 'workspace-import-staging'),
    status: path.join(home, '.workspace-ui-import-status'),
  };
}

function json(res, status, value) {
  res.writeHead(status, {
    'Content-Type': 'application/json; charset=utf-8',
    'Cache-Control': 'no-store',
    'X-Content-Type-Options': 'nosniff',
  });
  res.end(JSON.stringify(value));
}

function hostName(value) {
  try {
    const input = String(value || '');
    const url = new URL(input.includes('://') ? input : `http://${input}`);
    return url.hostname.toLowerCase();
  } catch { return ''; }
}

function assertLocalRequest(req, write = false) {
  const address = req.socket.remoteAddress || '';
  const local = address === '127.0.0.1' || address === '::1' || address === '::ffff:127.0.0.1';
  const host = String(req.headers.host || '').toLowerCase();
  const requestHost = hostName(host);
  const allowedHosts = new Set(['localhost', '127.0.0.1', '[::1]']);
  const configuredHosts = new Set();
  for (const configured of [process.env.DSH_BIND, process.env.DSH_PUBLIC_URL, process.env.DSH_TRUSTED_HOST]) {
    if (configured) {
      const configuredHost = hostName(configured);
      if (configuredHost) {
        allowedHosts.add(configuredHost);
        configuredHosts.add(configuredHost);
      }
    }
  }
  if (!requestHost || !allowedHosts.has(requestHost)) {
    throw Object.assign(new Error('此主机名未配置为 DSH 访问地址'), { status: 403 });
  }
  if (!local && !configuredHosts.has(requestHost)) {
    throw Object.assign(new Error('工作区管理接口只接受已配置的 DSH 主机'), { status: 403 });
  }
  if (write) {
    let origin;
    try { origin = new URL(req.headers.origin || ''); } catch { throw Object.assign(new Error('缺少有效的同源请求来源'), { status: 403 }); }
    if (!host || origin.host !== host || !['http:', 'https:'].includes(origin.protocol)) {
      throw Object.assign(new Error('跨站请求已拒绝'), { status: 403 });
    }
    const fetchSite = req.headers['sec-fetch-site'];
    if (fetchSite && fetchSite !== 'same-origin' && fetchSite !== 'none') {
      throw Object.assign(new Error('跨站请求已拒绝'), { status: 403 });
    }
  }
}

function admitOwnerRequest(connection, req, res) {
  let admission;
  try { admission = connection?.admit(req); }
  catch {
    json(res, 503, { error: 'DSH 登录验证暂不可用' });
    return false;
  }
  if (!admission || typeof admission !== 'object') {
    json(res, 503, { error: 'DSH 登录验证暂不可用' });
    return false;
  }
  if ('rejection' in admission) {
    json(res, admission.rejection, { error: '请先通过 DSH 登录后再管理工作区' });
    return false;
  }
  if (admission.peer?.principal?.kind !== 'owner') {
    json(res, 403, { error: '只有 DSH 所有者可以管理工作区' });
    return false;
  }
  return true;
}

async function readJson(req, limit = 64 * 1024) {
  const chunks = [];
  let size = 0;
  for await (const chunk of req) {
    size += chunk.length;
    if (size > limit) throw Object.assign(new Error('请求内容过大'), { status: 413 });
    chunks.push(chunk);
  }
  try { return JSON.parse(Buffer.concat(chunks).toString('utf8')); }
  catch { throw Object.assign(new Error('JSON 格式无效'), { status: 400 }); }
}

async function runWorkspace(tool, home, args) {
  try {
    const result = await execFileAsync('bash', [tool, ...args], {
      cwd: home,
      env: { ...process.env, DSH_HOME: home },
      maxBuffer: 8 * 1024 * 1024,
      timeout: 30 * 60 * 1000,
    });
    return `${result.stdout || ''}${result.stderr || ''}`;
  } catch (error) {
    const output = `${error.stdout || ''}${error.stderr || ''}`.trim();
    throw Object.assign(new Error(output || error.message || '工作区命令执行失败'), { status: 400 });
  }
}

function safeId(value) {
  if (typeof value !== 'string' || !/^[a-f0-9-]{36}$/.test(value)) {
    throw Object.assign(new Error('导入任务编号无效'), { status: 400 });
  }
  return value;
}

function importOptions(input) {
  const args = [];
  if (input.restoreFiles === true) args.push('--restore-files');
  if (input.force === true) args.push('--force');
  const maps = Array.isArray(input.maps) ? input.maps : [];
  if (maps.length > 32) throw Object.assign(new Error('路径映射最多 32 条'), { status: 400 });
  for (const mapping of maps) {
    const oldPath = String(mapping?.oldPath || '').trim();
    const newPath = String(mapping?.newPath || '').trim();
    if (!oldPath || !newPath || oldPath.includes('\0') || newPath.includes('\0')) {
      throw Object.assign(new Error('路径映射的源路径和目标路径都必须填写'), { status: 400 });
    }
    args.push('--map', `${oldPath}=${newPath}`);
  }
  return args;
}

async function archivePath(config, id) {
  const archive = path.join(config.staging, `${safeId(id)}.tar.gz`);
  try { await stat(archive); return archive; }
  catch { throw Object.assign(new Error('上传的归档已过期，请重新选择文件'), { status: 404 }); }
}

async function removeExpiredUploads(directory) {
  const entries = await readdir(directory, { withFileTypes: true });
  const cutoff = Date.now() - 24 * 60 * 60 * 1000;
  await Promise.all(entries.filter(entry => entry.isFile() && /^[a-f0-9-]{36}\.tar\.gz$/.test(entry.name)).map(async entry => {
    const file = path.join(directory, entry.name);
    if ((await stat(file)).mtimeMs < cutoff) await unlink(file).catch(() => {});
  }));
}

async function verifyAndPreview(config, archive, options) {
  const verified = await runWorkspace(config.tool, config.home, ['inspect', archive, '--verify']);
  const plan = await runWorkspace(config.tool, config.home, ['import', archive, ...options, '--dry-run', '--allow-running']);
  return { verified, plan };
}

async function route(req, res, connection) {
  const config = locations();
  try {
    if (!admitOwnerRequest(connection, req, res)) return;
    assertLocalRequest(req, req.method !== 'GET' && req.method !== 'HEAD');
    const url = new URL(req.url, 'http://localhost');
    const action = url.pathname.startsWith(apiRoot) ? url.pathname.slice(apiRoot.length) : '';
    if (importQueued && action !== 'status') throw Object.assign(new Error('工作区正在导入，其他操作暂不可用'), { status: 409 });

    if (url.pathname === `${apiRoot}status` && req.method === 'GET') {
      const [workspaces, importStatus] = await Promise.all([
        runWorkspace(config.tool, config.home, ['list', '-v']).catch(error => `读取失败：${error.message}`),
        readFile(config.status, 'utf8').catch(() => 'idle'),
      ]);
      return json(res, 200, { workspaces, importStatus: importStatus.trim() });
    }

    if (url.pathname === `${apiRoot}export` && req.method === 'POST') {
      const input = await readJson(req);
      await mkdir(config.exports, { recursive: true, mode: 0o700 });
      await chmod(config.exports, 0o700);
      const args = ['export', '--all', '--out', config.exports];
      if (input.withFiles === true) args.push('--with-files');
      const output = await runWorkspace(config.tool, config.home, args);
      const candidates = (await readdir(config.exports))
        .filter(name => /^dsh-workspace-.*-\d{8}-\d{6}\.tar\.gz$/.test(name));
      const recent = await Promise.all(candidates.map(async name => ({ name, modified: (await stat(path.join(config.exports, name))).mtimeMs })));
      recent.sort((a, b) => b.modified - a.modified);
      if (!recent[0]) throw new Error('导出命令完成，但没有找到生成的归档文件');
      await chmod(path.join(config.exports, recent[0].name), 0o600);
      return json(res, 200, { fileName: recent[0].name, downloadUrl: `${routeRoot}download?name=${encodeURIComponent(recent[0].name)}`, output });
    }

    if (url.pathname === `${apiRoot}upload` && req.method === 'POST') {
      const rawName = String(req.headers['x-file-name'] || '');
      let fileName;
      try { fileName = decodeURIComponent(rawName); } catch { fileName = ''; }
      if (!fileName.toLowerCase().endsWith('.tar.gz') || fileName.includes('/') || fileName.includes('\\')) {
        throw Object.assign(new Error('请选择 .tar.gz 工作区备份'), { status: 400 });
      }
      await mkdir(config.staging, { recursive: true, mode: 0o700 });
      await chmod(config.staging, 0o700);
      await removeExpiredUploads(config.staging);
      const id = randomUUID();
      const archive = path.join(config.staging, `${id}.tar.gz`);
      let size = 0;
      let prefix = Buffer.alloc(0);
      const limiter = new Transform({
        transform(chunk, _encoding, callback) {
          size += chunk.length;
          if (size > maxUploadBytes) return callback(Object.assign(new Error('归档超过 5 GiB'), { status: 413 }));
          if (prefix.length < 2) prefix = Buffer.concat([prefix, chunk.subarray(0, 2 - prefix.length)]);
          if (size >= 2 && !(prefix[0] === 0x1f && prefix[1] === 0x8b)) return callback(Object.assign(new Error('文件不是 gzip 归档'), { status: 400 }));
          callback(null, chunk);
        },
      });
      try {
        await pipeline(req, limiter, createWriteStream(archive, { flags: 'wx', mode: 0o600 }));
        if (size < 2) throw Object.assign(new Error('上传内容为空'), { status: 400 });
        await runWorkspace(config.tool, config.home, ['inspect', archive, '--verify']);
      } catch (error) {
        await unlink(archive).catch(() => {});
        throw error;
      }
      return json(res, 201, { id, fileName, size, ready: true });
    }

    if (url.pathname === `${apiRoot}preview` && req.method === 'POST') {
      const input = await readJson(req);
      const archive = await archivePath(config, input.id);
      const options = importOptions(input);
      const result = await verifyAndPreview(config, archive, options);
      return json(res, 200, { verified: result.verified, plan: result.plan });
    }

    if (url.pathname === `${apiRoot}import` && req.method === 'POST') {
      if (importQueued) throw Object.assign(new Error('已有工作区导入正在进行'), { status: 409 });
      importQueued = true;
      try {
        const input = await readJson(req);
        const archive = await archivePath(config, input.id);
        const options = importOptions(input);
        await verifyAndPreview(config, archive, options);
        const runner = config.runner;
        let control = config.control;
        try { await stat(control); }
        catch { control = path.join(path.dirname(config.tool), 'dshctl.sh'); }
        await Promise.all([stat(runner), stat(control), stat(config.tool)]);
        const port = process.env.DSH_PORT || '3080';
        if (!/^[0-9]{1,5}$/.test(port)) throw Object.assign(new Error('DSH_PORT 配置无效'), { status: 500 });
        const args = [archive, config.tool, control, config.home, config.status, port, ...options];
        await writeFile(config.status, 'queued');
        const child = spawn('bash', [runner, ...args], {
          cwd: config.home,
          env: { ...process.env, DSH_HOME: config.home },
          detached: true,
          stdio: 'ignore',
        });
        child.once('error', async error => {
          importQueued = false;
          await writeFile(config.status, `failed: ${error.message}`).catch(() => {});
        });
        child.once('exit', () => { importQueued = false; });
        child.unref();
        return json(res, 202, { accepted: true, message: '正在停止 DSH、导入并重启服务。页面会短暂断开。' });
      } catch (error) {
        importQueued = false;
        throw error;
      }
    }

    if (url.pathname === `${routeRoot}/download` && req.method === 'GET') {
      const name = url.searchParams.get('name') || '';
      if (!/^dsh-workspace-[a-zA-Z0-9_-]+-\d{8}-\d{6}\.tar\.gz$/.test(name)) {
        throw Object.assign(new Error('下载文件名无效'), { status: 400 });
      }
      const file = path.join(config.exports, name);
      const info = await stat(file);
      res.writeHead(200, {
        'Content-Type': 'application/gzip',
        'Content-Length': info.size,
        'Content-Disposition': `attachment; filename*=UTF-8''${encodeURIComponent(name)}`,
        'Cache-Control': 'no-store',
        'X-Content-Type-Options': 'nosniff',
      });
      const stream = createReadStream(file);
      stream.once('error', error => {
        if (!res.headersSent) json(res, 500, { error: `无法读取归档：${error.message}` });
        else res.destroy(error);
      });
      return stream.pipe(res);
    }

    return json(res, 404, { error: '工作区管理接口不存在' });
  } catch (error) {
    return json(res, error.status || 500, { error: error.message || '工作区操作失败' });
  }
}

export const name = 'dsh-workspace-manager';
export const inject = ['connection', 'connection.authentication', 'webServer'];

export function apply(ctx) {
  ctx.inject(['connection', 'connection.authentication'], connection => {
    ctx.inject(['webServer'], web => {
      web.effect(() => web.webServer.register({
        kind: 'prefix',
        path: routeRoot,
        handler: (req, res) => route(req, res, connection.connection),
      }), 'dsh-workspace-manager HTTP routes');
    });
  });
}
