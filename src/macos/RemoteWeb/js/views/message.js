import { h } from '../dom.js';
import { fillMarkdown } from '../markdown.js';
import { fileCard, fileList } from './files.js';
import { t } from '../i18n.js';
import { copyButton } from '../clipboard.js';

const TOOL_STATE = {
  queued: t('Queued'), awaitingApproval: t('Waiting for approval'), running: t('Running'), completed: t('Completed'),
  failed: t('Failed'), timedOut: t('Timed out'), cancelled: t('Cancelled'), denied: t('Denied'), interrupted: t('Interrupted'),
};

const MESSAGE_STATE = { failed: t('Failed'), interrupted: t('Interrupted') };

/// A disclosure whose body is built the first time it is opened: most are never opened, and a
/// long conversation has hundreds of them.
export function disclosure(props, summary, openSet, key, buildBody) {
  const details = h('details', props, summary);
  let built = false;
  const build = () => {
    if (built) return;
    built = true;
    details.append(buildBody());
  };
  if (openSet.has(key)) {
    build();
    details.open = true;
  }
  details.addEventListener('toggle', () => {
    if (details.open) { build(); openSet.add(key); } else openSet.delete(key);
  });
  return details;
}

/// As the Mac's tool row shows it: nothing under a second, where the time says nothing to the
/// reader (`ToolCallDurationFormat`).
function duration(ms) {
  if (ms == null || ms < 1000) return null;
  if (ms < 60000) return `${(Math.floor(ms / 100) / 10).toFixed(1)}s`;
  const seconds = Math.floor(ms / 1000);
  return `${Math.floor(seconds / 60)}m ${String(seconds % 60).padStart(2, '0')}s`;
}

export function renderAnsweredQuestions(aq) {
  if (!aq?.items?.length) return null;
  const blocks = aq.items.map((item) => h('div', { class: 'aq-item' },
    h('div', { class: 'aq-question' }, item.question),
    item.labels?.length ? h('div', { class: 'aq-answer' }, item.labels.join('、')) : null,
    item.otherText ? h('div', { class: 'aq-answer' }, item.otherText) : null));
  return h('div', { class: 'answered-questions' },
    ...blocks,
    aq.statusText ? h('div', { class: 'aq-status' }, aq.statusText) : null);
}

export function renderChangeNotice(tool) {
  const paths = tool?.changedFilesOnFailure || [];
  if (!paths.length) return null;
  const names = paths.map((p) => p.split('/').pop() || p).join(', ');
  return h('div', { class: 'change-notice' },
    h('div', { class: 'change-notice-title' }, t('Failed, but files were changed (%lld)', paths.length)),
    h('div', { class: 'change-notice-paths' }, names));
}

export function renderSubagentCards(tasks) {
  if (!tasks?.length) return null;
  return h('div', { class: 'subagent-cards' },
    ...tasks.map((task) => {
      const active = task.status === 'queued' || task.status === 'running';
      return h('div', { class: `subagent-card${active ? ' active' : ''}` },
        h('div', { class: 'subagent-head' },
          active ? h('span', { class: 'dot' }) : null,
          h('span', { class: 'subagent-title' }, task.title),
          h('span', { class: 'subagent-meta' }, `${task.role} · ${task.statusLabel}`)),
        task.summary ? h('div', { class: 'subagent-body' }, task.summary) : null,
        task.failure && !task.summary ? h('div', { class: 'subagent-body subagent-failure' }, task.failure) : null);
    }));
}

/// A tool call, and under it, as on the Mac, the workspace file a file tool reads or writes. A
/// call that completed shows no state, as on the Mac; its summary is the Mac's.
function toolCall(tool, openTools, { inFold = false } = {}) {
  if (tool.answeredQuestions && !inFold) {
    return renderAnsweredQuestions(tool.answeredQuestions);
  }
  if (tool.subagentTasks?.length && !inFold) {
    return renderSubagentCards(tool.subagentTasks);
  }
  const state = [tool.shellExitCode != null ? `exit ${tool.shellExitCode}` : null, tool.state === 'completed' ? null : TOOL_STATE[tool.state] || tool.state, duration(tool.durationMs)].filter(Boolean).join(' · ');
  const details = disclosure({ class: 'tool', dataset: { toolId: tool.id } },
    h('summary', {},
      h('span', { class: 'tool-name' }, tool.name),
      tool.summary ? h('span', { class: 'tool-summary' }, tool.summary) : null,
      state ? h('span', { class: `tool-state ${tool.state}` }, state) : null),
    openTools, tool.id,
    () => h('div', { class: 'tool-body' },
      tool.input ? [h('h4', {}, t('Input')), h('pre', {}, tool.input), tool.inputTruncated ? h('div', { class: 'truncated' }, t('Truncated; see the full content on the Mac')) : null] : null,
      tool.output ? [h('h4', {}, t('Output')), h('pre', {}, tool.output), tool.outputTruncated ? h('div', { class: 'truncated' }, t('Truncated; see the full content on the Mac')) : null] : null,
      tool.errorMessage && tool.errorMessage !== tool.output ? [h('h4', {}, t('Error')), h('pre', {}, tool.errorMessage)] : null));
  const items = [details];
  if (tool.changedFilesOnFailure?.length) items.push(renderChangeNotice(tool));
  if (tool.file) items.push(fileCard(tool.file));
  return items.length === 1 ? details : items;
}

/// One message as an element. Re-rendered whole on every upsert; `ui` keeps which disclosure
/// sections the user opened so a re-render does not collapse them. `hidesReasoning`: a folded
/// turn's answer, whose reasoning is in the turn's history. `files`: the delivered files shown
/// under the message, its own unless a folded turn gathers them on its answer.
export function renderMessage(message, ui, { hidesReasoning = false, files = message.files, inFold = false } = {}) {
  if (message.role === 'user') {
    return h('article', { class: `msg msg-user${message.isSystemNotice ? ' msg-notice' : ''} state-${message.state}`, dataset: { id: message.id } },
      h('div', { class: 'bubble' }, message.content),
      fileList(message.attachments, { thumbnails: true }),
      !message.isSystemNotice && message.state !== 'streaming' && message.content.trim()
        ? h('div', { class: 'message-actions' }, copyButton(message.content, t('Copy Message'), 'copy-message')) : null,
      MESSAGE_STATE[message.state] ? h('div', { class: 'msg-meta' }, MESSAGE_STATE[message.state]) : null);
  }

  const streaming = message.state === 'streaming';
  const article = h('article', { class: `msg msg-assistant state-${message.state}`, dataset: { id: message.id } });
  if (message.reasoning && !hidesReasoning) {
    article.append(disclosure({ class: 'reasoning' },
      h('summary', {}, streaming && !message.content ? t('Thinking…') : t('Thought process')),
      ui.openReasoning, message.id,
      () => h('div', { class: 'reasoning-text' }, message.reasoning)));
  }
  if (message.content) {
    const body = h('div', { class: 'markdown' });
    ui.generative ||= new Map();
    fillMarkdown(body, message.content, { id: message.id, streaming, cache: ui.generative });
    article.append(body);
  }
  const actions = [];
  if (message.content) actions.push(copyButton(message.content, t('Copy Message'), 'copy-message'));
  if (actions.length) article.append(h('div', { class: 'message-actions' }, actions));
  if (message.toolCalls.length) {
    article.append(h('div', { class: 'tools' }, message.toolCalls.flatMap((call) => toolCall(call, ui.openTools, { inFold }))));
  }
  if (streaming && !message.content && !message.toolCalls.length) {
    article.append(h('div', { class: 'typing' }, h('span'), h('span'), h('span')));
  }
  const shown = fileList([...message.attachments, ...files]);
  if (shown) article.append(shown);
  const meta = [MESSAGE_STATE[message.state], message.model].filter(Boolean).join(' · ');
  if (meta && !streaming) article.append(h('div', { class: 'msg-meta' }, meta));
  return article;
}
