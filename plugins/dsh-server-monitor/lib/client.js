window.__ModuleLoader__.load({
  id: 'dsh-server-monitor',
  factory: function (require) {
    const React = require('react');
    const h = React.createElement;
    const { useEffect, useState } = React;

    function formatBytes(bytes) {
      if (!Number.isFinite(bytes)) return '—';
      const units = ['B', 'KiB', 'MiB', 'GiB', 'TiB'];
      let value = bytes;
      let unit = 0;
      while (value >= 1024 && unit < units.length - 1) { value /= 1024; unit += 1; }
      return `${value.toFixed(unit === 0 ? 0 : 1)} ${units[unit]}`;
    }

    function formatUptime(seconds) {
      const days = Math.floor(seconds / 86400);
      const hours = Math.floor((seconds % 86400) / 3600);
      const minutes = Math.floor((seconds % 3600) / 60);
      return days ? `${days} 天 ${hours} 小时` : `${hours} 小时 ${minutes} 分钟`;
    }

    function Meter({ label, percent, detail }) {
      const value = Number.isFinite(percent) ? Math.max(0, Math.min(100, percent)) : 0;
      const color = value >= 90 ? '#dc4c4c' : value >= 75 ? '#d28b22' : '#3d8b74';
      return h('div', { style: { padding: 16, border: '1px solid #dbe3ea', borderRadius: 10, background: '#fff' } },
        h('div', { style: { display: 'flex', justifyContent: 'space-between', alignItems: 'baseline', marginBottom: 10 } },
          h('strong', null, label),
          h('span', { style: { fontSize: 22, fontWeight: 700, color } }, Number.isFinite(percent) ? `${percent.toFixed(1)}%` : '采样中')),
        h('div', { style: { height: 8, overflow: 'hidden', borderRadius: 8, background: '#e8edf1' } },
          h('div', { style: { width: `${value}%`, height: '100%', background: color, transition: 'width 300ms ease' } })),
        h('div', { style: { marginTop: 9, color: '#526174', fontSize: 13 } }, detail));
    }

    function MonitorIcon({ size = 24, active = false }) {
      return h('svg', {
        width: size,
        height: size,
        viewBox: '0 0 24 24',
        fill: 'none',
        stroke: 'currentColor',
        strokeWidth: 1.8,
        strokeLinecap: 'round',
        strokeLinejoin: 'round',
        'aria-hidden': true,
        style: { opacity: active ? 1 : 0.82 },
      },
      h('rect', { x: 3, y: 4, width: 18, height: 13, rx: 2 }),
      h('path', { d: 'M7 20h10M12 17v3M7 13l3-3 2 2 4-5' }));
    }

    function ServerMonitor() {
      const [data, setData] = useState(null);
      const [error, setError] = useState('');

      useEffect(() => {
        let active = true;
        const refresh = async () => {
          try {
            const response = await fetch('/dsh-server-monitor/api/status', { credentials: 'same-origin', cache: 'no-store' });
            const result = await response.json();
            if (!response.ok) throw new Error(result.error || '读取服务器状态失败');
            if (active) { setData(result); setError(''); }
          } catch (cause) { if (active) setError(cause.message); }
        };
        refresh();
        const timer = setInterval(refresh, 3000);
        return () => { active = false; clearInterval(timer); };
      }, []);

      const server = data?.server;
      const memory = data?.memory;
      const disk = data?.disk;
      const card = { padding: 16, border: '1px solid #dbe3ea', borderRadius: 10, background: '#fff' };
      const detail = { color: '#526174', fontSize: 13, lineHeight: 1.8 };

      return h('main', { style: { maxWidth: 1100, margin: '0 auto', padding: 24, color: '#17212b', background: '#f4f7fa', minHeight: '100%' } },
        h('div', { style: { display: 'flex', justifyContent: 'space-between', alignItems: 'baseline', gap: 12, marginBottom: 18 } },
          h('h2', { style: { margin: 0, fontSize: 22 } }, '服务器状态'),
          h('span', { style: detail }, data ? `每 3 秒刷新 · ${new Date(data.sampledAt).toLocaleTimeString()}` : '正在连接…')),
        error ? h('p', { role: 'status', style: { ...detail, color: '#a33', padding: 12, background: '#fff0f0', borderRadius: 8 } }, error) : null,
        h('section', { style: { display: 'grid', gridTemplateColumns: 'repeat(auto-fit, minmax(220px, 1fr))', gap: 12 } },
          h(Meter, { label: 'CPU 使用率', percent: data?.cpu, detail: server ? `${server.cpuCores} 核 · ${server.cpuModel}` : '等待采样' }),
          h(Meter, { label: '内存使用率', percent: memory?.percent, detail: memory ? `${formatBytes(memory.used)} / ${formatBytes(memory.total)}` : '等待采样' }),
          h(Meter, { label: '硬盘使用率', percent: disk?.percent, detail: disk ? `${formatBytes(disk.used)} / ${formatBytes(disk.total)}` : '等待采样' })),
        server ? h('section', { style: { ...card, marginTop: 16 } },
          h('h3', { style: { margin: '0 0 10px' } }, '服务器信息'),
          h('div', { style: { display: 'grid', gridTemplateColumns: 'repeat(auto-fit, minmax(230px, 1fr))', gap: '4px 20px' } },
            h('div', { style: detail }, `主机名：${server.hostname}`),
            h('div', { style: detail }, `系统：${server.platform} · ${server.architecture}`),
            h('div', { style: detail }, `运行时间：${formatUptime(server.uptime)}`),
            h('div', { style: detail }, `Node.js：${server.nodeVersion}`),
            h('div', { style: { ...detail, gridColumn: '1 / -1', overflowWrap: 'anywhere' } }, `数据盘路径：${disk?.path || '—'}`))) : null);
    }

    return {
      name: 'dsh-server-monitor',
      inject: ['slots'],
      apply(ctx) {
        ctx.slots.inject('sidebar.panellist', () => {
          ctx.slots.register(
            { name: 'sidebar.panellist', id: 'dsh-server-monitor', label: '服务器状态', order: 90 },
            MonitorIcon,
          );
        });
        ctx.slots.inject('main', () => {
          ctx.slots.register(
            { name: 'main', key: 'dsh-server-monitor' },
            ServerMonitor,
          );
        });
      },
    };
  },
});
