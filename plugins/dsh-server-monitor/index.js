import { readFile, statfs } from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';

const routeRoot = '/dsh-server-monitor';
let previousCpu = null;

async function readCpuTimes() {
  const contents = await readFile('/proc/stat', 'utf8');
  const line = contents.split('\n', 1)[0];
  const values = line.trim().split(/\s+/).slice(1).map(Number);
  const idle = values[3] + (values[4] || 0);
  return { total: values.reduce((sum, value) => sum + value, 0), idle };
}

async function cpuUsage() {
  const current = await readCpuTimes();
  const previous = previousCpu;
  previousCpu = current;
  if (!previous) return null;
  const total = current.total - previous.total;
  const idle = current.idle - previous.idle;
  if (total <= 0) return null;
  return Math.round(((total - idle) / total) * 1000) / 10;
}

async function memoryUsage() {
  const contents = await readFile('/proc/meminfo', 'utf8');
  const values = Object.fromEntries(contents.split('\n').map(line => {
    const match = line.match(/^([^:]+):\s+(\d+)\s+kB$/);
    return match ? [match[1], Number(match[2]) * 1024] : [];
  }).filter(entry => entry.length));
  const total = values.MemTotal || 0;
  const available = values.MemAvailable ?? values.MemFree ?? 0;
  return { total, used: Math.max(0, total - available), percent: total ? Math.round(((total - available) / total) * 1000) / 10 : null };
}

async function diskUsage() {
  const target = process.env.DSH_HOME || path.join(os.homedir(), 'dsh-home');
  const stats = await statfs(target);
  const total = stats.blocks * stats.bsize;
  const free = stats.bavail * stats.bsize;
  const used = total - free;
  return { path: target, total, used, percent: total ? Math.round((used / total) * 1000) / 10 : null };
}

function json(res, status, body) {
  res.writeHead(status, {
    'Content-Type': 'application/json; charset=utf-8',
    'Cache-Control': 'no-store',
    'X-Content-Type-Options': 'nosniff',
  });
  res.end(JSON.stringify(body));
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
    json(res, admission.rejection, { error: '请先通过 DSH 登录' });
    return false;
  }
  if (admission.peer?.principal?.kind !== 'owner') {
    json(res, 403, { error: '只有 DSH 所有者可以查看服务器状态' });
    return false;
  }
  return true;
}

async function route(req, res, connection) {
  if (!admitOwnerRequest(connection, req, res)) return;
  if (req.method !== 'GET' || new URL(req.url, 'http://localhost').pathname !== `${routeRoot}/api/status`) {
    return json(res, 404, { error: '监控接口不存在' });
  }

  try {
    const [cpu, memory, disk, release] = await Promise.all([
      cpuUsage(), memoryUsage(), diskUsage(), readFile('/etc/os-release', 'utf8').catch(() => ''),
    ]);
    const prettyName = release.match(/^PRETTY_NAME="?([^"\n]+)"?/m)?.[1] || `${os.type()} ${os.release()}`;
    return json(res, 200, {
      sampledAt: new Date().toISOString(),
      cpu,
      memory,
      disk,
      server: {
        hostname: os.hostname(),
        platform: prettyName,
        kernel: os.release(),
        architecture: os.arch(),
        uptime: os.uptime(),
        cpuModel: os.cpus()[0]?.model || '未知',
        cpuCores: os.cpus().length,
        nodeVersion: process.version,
      },
    });
  } catch (error) {
    return json(res, 500, { error: `读取服务器状态失败：${error.message}` });
  }
}

export const name = 'dsh-server-monitor';
export const inject = ['connection', 'connection.authentication', 'webServer'];

export function apply(ctx) {
  ctx.inject(['connection', 'connection.authentication'], connection => {
    ctx.inject(['webServer'], web => {
      web.effect(() => web.webServer.register({
        kind: 'prefix',
        path: routeRoot,
        handler: (req, res) => route(req, res, connection.connection),
      }), 'dsh-server-monitor HTTP routes');
    });
  });
}
