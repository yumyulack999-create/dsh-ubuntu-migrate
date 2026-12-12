import assert from 'node:assert/strict';
import test from 'node:test';
import { apply as applyWorkspaceManager } from '../plugins/dsh-workspace-manager/index.js';
import { apply as applyServerMonitor } from '../plugins/dsh-server-monitor/index.js';

function registeredRoute(apply, connection) {
  const routes = [];
  const web = {
    webServer: {
      register(route) {
        routes.push(route);
        return () => {};
      },
    },
    effect(effect) { return effect(); },
  };
  const context = {
    inject(names, callback) {
      if (names.includes('connection')) callback({ connection });
      else if (names.includes('webServer')) callback(web);
    },
  };

  apply(context);
  assert.equal(routes.length, 1);
  return routes[0];
}

async function request(route, req) {
  const res = {
    status: 0,
    headers: {},
    body: '',
    writeHead(status, headers = {}) {
      this.status = status;
      this.headers = headers;
    },
    end(body = '') { this.body = String(body); },
  };
  await route.handler(req, res);
  return res;
}

const ownerConnection = {
  admit: () => ({ peer: { principal: { kind: 'owner' } } }),
};

test('workspace manager registers a matching prefix and authenticates requests', async () => {
  const route = registeredRoute(applyWorkspaceManager, ownerConnection);
  assert.equal(route.kind, 'prefix');
  assert.equal(route.path, '/dsh-workspace-manager');

  const deniedRoute = registeredRoute(applyWorkspaceManager, {
    admit: () => ({ rejection: 401 }),
  });
  const denied = await request(deniedRoute, {
    method: 'GET',
    url: '/dsh-workspace-manager/api/status',
    headers: { host: 'localhost' },
    socket: { remoteAddress: '127.0.0.1' },
  });
  assert.equal(denied.status, 401);
  assert.equal(JSON.parse(denied.body).error, '请先通过 DSH 登录后再管理工作区');

  const matched = await request(route, {
    method: 'GET',
    url: '/dsh-workspace-manager/unmatched',
    headers: { host: 'localhost' },
    socket: { remoteAddress: '127.0.0.1' },
  });
  assert.equal(matched.status, 404);
  assert.equal(matched.headers['Content-Type'], 'application/json; charset=utf-8');
});

test('server monitor registers a matching prefix and authenticates requests', async () => {
  const route = registeredRoute(applyServerMonitor, ownerConnection);
  assert.equal(route.kind, 'prefix');
  assert.equal(route.path, '/dsh-server-monitor');

  const deniedRoute = registeredRoute(applyServerMonitor, {
    admit: () => ({ rejection: 401 }),
  });
  const denied = await request(deniedRoute, {
    method: 'GET',
    url: '/dsh-server-monitor/api/status',
    headers: { host: 'localhost' },
    socket: { remoteAddress: '127.0.0.1' },
  });
  assert.equal(denied.status, 401);
  assert.equal(JSON.parse(denied.body).error, '请先通过 DSH 登录');

  const matched = await request(route, {
    method: 'GET',
    url: '/dsh-server-monitor/unmatched',
    headers: { host: 'localhost' },
    socket: { remoteAddress: '127.0.0.1' },
  });
  assert.equal(matched.status, 404);
  assert.equal(matched.headers['Content-Type'], 'application/json; charset=utf-8');
});
