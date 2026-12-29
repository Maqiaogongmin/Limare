import { h, clear } from '../dom.js';
import { t } from '../i18n.js';

/// The request Limare is waiting on, over every page (the Mac shows the same one).
export function renderApprovals(layer, store, connection) {
  clear(layer);
  const approval = store.approvals[0];
  if (!approval) return;
  let busy = false;
  const buttons = [];
  const resolve = async (approved, options = {}) => {
    if (busy) return;
    busy = true;
    buttons.forEach((b) => { b.disabled = true; });
    const payload = { kind: approval.kind, approvalID: approval.id, approved };
    if (options.rememberMCPTool) payload.rememberMCPTool = true;
    if (options.rememberBrowserSite) payload.rememberBrowserSite = true;
    const result = await connection.request('approval.resolve', payload);
    if (!result.ok && result.error !== 'approvalNotPending') {
      busy = false;
      buttons.forEach((b) => { b.disabled = false; });
    }
  };

  const hasMCP = !!approval.canRememberMCPTool;
  const hasSite = !!(approval.browserSite && approval.conversationID);
  const hasRemember = hasMCP || hasSite;

  const deny = h('button', {}, t('Deny'));
  deny.addEventListener('click', () => resolve(false));
  buttons.push(deny);

  if (hasMCP) {
    const allowMCP = h('button', {}, t('Always Allow This MCP Tool'));
    allowMCP.addEventListener('click', () => resolve(true, { rememberMCPTool: true }));
    buttons.push(allowMCP);
  }
  if (hasSite) {
    const allowSite = h('button', {}, t('Allow Site for This Conversation'));
    allowSite.addEventListener('click', () => resolve(true, { rememberBrowserSite: true }));
    buttons.push(allowSite);
  }

  const allow = h('button', { class: 'primary' }, hasRemember ? t('Allow Once') : t('Allow'));
  allow.addEventListener('click', () => resolve(true));
  buttons.push(allow);
  if (!connection.isLive) buttons.forEach((b) => { b.disabled = true; });

  const from = approval.conversationID
    ? h('div', { class: 'from' }, t('From'), ' ',
      h('button', { onclick: () => { location.hash = `#/c/${approval.conversationID}`; } }, approval.conversationTitle || t('Conversation')))
    : null;

  const body = [h('h2', {}, t('%@ needs approval', approval.toolName)), from,
    approval.summary ? h('div', { class: 'field' }, approval.summary) : null,
    approval.browserSite ? h('div', { class: 'field' }, h('h4', {}, t('Site')), h('pre', {}, approval.browserSite)) : null,
    h('div', { class: 'flags' },
      approval.isHighRisk ? h('span', { class: 'badge high' }, t('High risk')) : null,
      approval.requestsNetwork ? h('span', { class: 'badge' }, t('Uses the network')) : null),
    approval.command ? h('div', { class: 'field' }, h('h4', {}, t('Command')), h('pre', {}, approval.command)) : null,
    approval.affectedPaths.length ? h('div', { class: 'field' }, h('h4', {}, t('Paths')), h('pre', {}, approval.affectedPaths.join('\n'))) : null,
    approval.environmentKeys.length ? h('div', { class: 'field' }, h('h4', {}, t('Environment variables (values hidden)')), h('pre', {}, approval.environmentKeys.join(', '))) : null,
    approval.reason ? h('div', { class: 'field' }, h('h4', {}, t('Reason')), approval.reason) : null];

  layer.append(h('div', { class: 'sheet-backdrop' },
    h('div', { class: 'sheet', role: 'dialog', 'aria-modal': 'true' },
      body,
      h('div', { class: hasRemember ? 'buttons stacked' : 'buttons' }, ...buttons),
      store.approvals.length > 1 ? h('div', { class: 'more' }, t('Waiting for approval: %lld more', store.approvals.length - 1)) : null)));
}
