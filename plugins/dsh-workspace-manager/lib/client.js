window.__ModuleLoader__.load({
  id: 'dsh-workspace-manager',
  factory: function (require) {
    const React = require('react');
    const h = React.createElement;
    const { useEffect, useState } = React;
    const apiRoot = '/dsh-workspace-manager/api/';

    async function request(action, options = {}) {
      const response = await fetch(`${apiRoot}${action}`, {
        credentials: 'same-origin',
        ...options,
      });
      const result = await response.json().catch(() => ({}));
      if (!response.ok) throw new Error(result.error || '工作区操作失败');
      return result;
    }

    function WorkspaceSection() {
      const [status, setStatus] = useState({ workspaces: '正在读取工作区…', importStatus: 'idle' });
      const [file, setFile] = useState(null);
      const [staged, setStaged] = useState(null);
      const [plan, setPlan] = useState('');
      const [notice, setNotice] = useState('');
      const [busy, setBusy] = useState(false);
      const [withFiles, setWithFiles] = useState(false);
      const [restoreFiles, setRestoreFiles] = useState(false);
      const [force, setForce] = useState(false);
      const [mapText, setMapText] = useState('');

      const refresh = async () => {
        try { setStatus(await request('status')); }
        catch (error) { setNotice(error.message); }
      };
      useEffect(() => { refresh(); }, []);

      const mapOptions = () => mapText.split('\n').map(line => line.trim()).filter(Boolean).map(line => {
        const separator = line.indexOf('=>');
        if (separator < 1 || separator === line.length - 2) throw new Error('路径映射请按“源路径 => 新路径”逐行填写');
        return { oldPath: line.slice(0, separator).trim(), newPath: line.slice(separator + 2).trim() };
      });

      const options = () => ({ restoreFiles, force, maps: mapOptions() });
      const importLabels = { idle: '', queued: '导入任务已排队，DSH 即将重启', running: '正在导入，DSH 即将重启', imported: '导入完成，正在启动 DSH', complete: '最近一次导入已完成', failed: '最近一次导入失败，请查看导入日志', 'restart-failed': '导入完成但 DSH 未能启动，请查看导入日志' };
      const preview = async id => {
        setBusy(true); setNotice('正在校验归档并生成导入计划…'); setPlan('');
        try {
          const result = await request('preview', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ id, ...options() }) });
          setPlan(result.plan); setNotice('校验通过。核对计划后即可确认导入。');
        } catch (error) { setNotice(error.message); }
        finally { setBusy(false); }
      };

      const upload = async event => {
        const selected = event.target.files?.[0];
        setFile(selected || null); setStaged(null); setPlan('');
        if (!selected) return;
        setBusy(true); setNotice('正在上传并校验工作区归档…');
        try {
          const response = await fetch(`${apiRoot}upload`, {
            method: 'POST', credentials: 'same-origin',
            headers: { 'Content-Type': 'application/gzip', 'X-File-Name': encodeURIComponent(selected.name) },
            body: selected,
          });
          const result = await response.json().catch(() => ({}));
          if (!response.ok) throw new Error(result.error || '上传失败');
          setStaged(result); setNotice('归档校验通过。请先预览导入计划。');
          await preview(result.id);
        } catch (error) { setNotice(error.message); }
        finally { setBusy(false); }
      };

      const exportWorkspace = async () => {
        setBusy(true); setNotice('正在生成工作区归档…');
        try {
          const result = await request('export', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ withFiles }) });
          const anchor = document.createElement('a'); anchor.href = result.downloadUrl; anchor.download = result.fileName; anchor.click();
          setNotice(`已下载 ${result.fileName}`); await refresh();
        } catch (error) { setNotice(error.message); }
        finally { setBusy(false); }
      };

      const importWorkspace = async () => {
        if (!staged || !plan) return;
        setBusy(true); setNotice('正在提交导入，DSH 将短暂停止并自动重启…');
        try {
          const result = await request('import', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ id: staged.id, ...options() }) });
          setNotice(result.message || '导入已开始。服务重启后刷新页面即可继续使用。');
          setTimeout(() => window.location.reload(), 12000);
        } catch (error) { setNotice(error.message); setBusy(false); }
      };

      const inputStyle = { width: '100%', boxSizing: 'border-box', padding: '9px 11px', border: '1px solid #cbd5e1', borderRadius: 6, background: '#fff', color: '#17212b' };
      const buttonStyle = { padding: '9px 14px', border: '1px solid #52677e', borderRadius: 6, background: '#24384d', color: '#fff', cursor: busy ? 'wait' : 'pointer', opacity: busy ? 0.65 : 1 };
      const muted = { color: '#526174', fontSize: 13, lineHeight: 1.6 };

      return h('section', { style: { maxWidth: 940, margin: '0 auto', padding: '24px', color: '#17212b', background: '#f4f7fa', borderRadius: 10 } },
        h('h2', { style: { margin: '0 0 8px', fontSize: 22 } }, '工作区迁移'),
        h('p', { style: muted }, '备份包含完整会话与工具调用记忆、工作区登记、agent preset 和附件。项目文件可选打包。'),
        status.importStatus !== 'idle' ? h('p', { role: 'status', style: { ...muted, padding: 10, background: '#e8eef4', borderRadius: 6 } }, importLabels[status.importStatus] || `导入状态：${status.importStatus}`) : null,
        h('pre', { style: { ...inputStyle, whiteSpace: 'pre-wrap', maxHeight: 180, overflow: 'auto', background: '#fff' } }, status.workspaces),
        h('p', { style: { ...muted, fontSize: 12 } }, '正在写入的会话可能尚有事件未落盘。需要完整快照时，请等当前会话结束再导出。'),
        h('label', { style: { ...muted, display: 'flex', gap: 8, alignItems: 'center', margin: '12px 0' } },
          h('input', { type: 'checkbox', checked: withFiles, disabled: busy, onChange: event => setWithFiles(event.target.checked) }),
          '导出时附带工作区目录文件（默认排除 .git、node_modules 等）'),
        h('button', { type: 'button', disabled: busy, style: buttonStyle, onClick: exportWorkspace }, '导出全部工作区并下载 .tar.gz'),
        h('hr', { style: { border: 0, borderTop: '1px solid #cbd5e1', margin: '24px 0' } }),
        h('h3', { style: { margin: '0 0 8px' } }, '导入工作区'),
        h('p', { style: muted }, '选择在另一台机器导出的 .tar.gz（最大 5 GiB）。系统会先校验摘要并预览冲突，确认后自动停止、导入并重启 DSH。'),
        h('input', { type: 'file', accept: '.tar.gz,application/gzip', disabled: busy, onChange: upload, style: inputStyle }),
        staged ? h('p', { style: muted }, `${staged.fileName} · ${(staged.size / 1024 / 1024).toFixed(1)} MB`) : null,
        h('label', { style: { ...muted, display: 'flex', gap: 8, alignItems: 'center', margin: '12px 0' } },
          h('input', { type: 'checkbox', checked: restoreFiles, disabled: busy, onChange: event => { setRestoreFiles(event.target.checked); setPlan(''); } }),
          '恢复归档中的项目文件（不覆盖已有文件，除非启用强制冲突处理）'),
        h('label', { style: { ...muted, display: 'flex', gap: 8, alignItems: 'center', margin: '12px 0' } },
          h('input', { type: 'checkbox', checked: force, disabled: busy, onChange: event => { setForce(event.target.checked); setPlan(''); } }),
          '强制处理冲突（现有会话目录会先备份；请先阅读预览计划）'),
        h('label', { style: { ...muted, display: 'block', margin: '12px 0' } },
          '路径映射（可选，每行一条）',
          h('textarea', { value: mapText, disabled: busy, onChange: event => { setMapText(event.target.value); setPlan(''); }, placeholder: '/旧工作区路径 => /新工作区路径', rows: 3, style: { ...inputStyle, display: 'block', marginTop: 5, fontFamily: 'monospace' } })),
        staged ? h('button', { type: 'button', disabled: busy, style: { ...buttonStyle, background: '#fff', color: '#24384d', marginRight: 8 }, onClick: () => preview(staged.id) }, '重新预览计划') : null,
        plan ? h('button', { type: 'button', disabled: busy, style: { ...buttonStyle, background: '#8b3d2d', borderColor: '#8b3d2d' }, onClick: importWorkspace }, '确认导入并重启 DSH') : null,
        plan ? h('pre', { style: { ...inputStyle, whiteSpace: 'pre-wrap', maxHeight: 280, overflow: 'auto', marginTop: 16 } }, plan) : null,
        notice ? h('p', { role: 'status', style: { ...muted, marginTop: 16, padding: 12, background: '#e8eef4', borderRadius: 6 } }, notice) : null,
      );
    }

    return {
      name: 'dsh-workspace-manager',
      inject: ['slots'],
      apply(ctx) {
        ctx.slots.inject('settings.section', () => {
          ctx.slots.register(
            { name: 'settings.section', id: 'dsh-workspace-manager', label: '工作区迁移', order: 95 },
            WorkspaceSection,
          );
        });
      },
    };
  },
});
