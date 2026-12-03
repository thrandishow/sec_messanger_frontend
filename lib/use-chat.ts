'use client';

import { useCallback, useEffect, useRef, useState } from 'react';
import { api, ApiError, socketUrl, uploadFile, requestError } from './api';
import { chatReducer, initialState, type Action } from './chat-state';
import { errorText, validChannel, validMessage, validNickname, type ServerEvent, type User } from './protocol';
import { DirectoryRefresh, mayPublish, subscribedRooms, type Directory } from './room-directory';
import { BrokerLane, type Outgoing } from './broker-lane';
import { ChatHistory, type HistoryPage } from './chat-history';

export function useChat(user: User, onExpired: () => void) {
  const [state, setState] = useState(() => {
    const state = initialState();
    return window.matchMedia('(max-width: 760px)').matches ? { ...state, active: '' } : state;
  });
  // Socket frames, catalog completions and user commands may all arrive before React renders again.
  const current = useRef(state);
  const dispatch = useCallback((action: Action) => {
    const next = chatReducer(current.current, action);
    if (next !== current.current) { current.current = next; setState(next); }
  }, []);
  const ws = useRef<WebSocket | null>(null), lane = useRef<BrokerLane | null>(null);
  const [generation, setGeneration] = useState(0);
  const [resourceRevision, invalidateResources] = useState(0);
  const [directory, setDirectory] = useState<Directory | null>(null);
  const latest = useRef<Directory | null>(null), catalogReady = useRef(false);
  const services = useRef<{ catalog:DirectoryRefresh; history:ChatHistory } | null>(null);
  const [, historyChanged] = useState(0);
  const [uploading, setUploading] = useState(false);

  const readable = useCallback((target: string) => !!current.current.conversations[target] &&
    (!target.startsWith('#') || !!(catalogReady.current && latest.current?.channels.some(c => c.channel === target))), []);
  const report = useCallback((error: unknown) => dispatch({type:'notice', message:requestError(error)}), [dispatch]);
  useEffect(() => {
    const history = new ChatHistory((target, before, signal) => {
      const params = new URLSearchParams({target});
      if (before !== undefined) params.set('before', String(before));
      return api<HistoryPage>(`/api/history?${params}`, undefined, signal);
    }, (target, messages) => dispatch({type:'history', target, messages}), () => historyChanged(v => v + 1), report);
    const catalog = new DirectoryRefresh(signal => api<Directory>('/api/directory', undefined, signal), next => {
      latest.current = next; catalogReady.current = true;
      const rooms = next.channels.map(c => c.channel);
      dispatch({type:'catalog', targets:[...rooms, ...next.conversations], joined:new Set(rooms.filter(c => lane.current?.isJoined(c)))});
      history.retain(target => !!current.current.conversations[target]);
      setDirectory(next); // New Chat receives the entire authorized catalog, including locally closed rooms.
    }, report);
    services.current = {history, catalog};
    return () => { catalog.dispose(); history.dispose(); services.current = null; };
  }, [user.id, dispatch, report]);

  const refreshDirectory = useCallback((expectedRoom?: string): Promise<void> =>
    services.current?.catalog.refresh(expectedRoom) ?? Promise.reject(new DOMException('Session closed', 'AbortError')), []);
  const freshHistory = useCallback((target: string) => {
    if (current.current.status === 'connected' && readable(target)) void services.current?.history.refresh(target);
  }, [readable]);
  const activeReadable = readable(state.active);
  useEffect(() => {
    if (activeReadable && state.status === 'connected') freshHistory(state.active);
  }, [state.active, state.status, activeReadable, freshHistory]);
  const loadOlder = async () => {
    const target = current.current.active;
    if (current.current.status === 'connected' && readable(target)) await services.current?.history.older(target);
  };

  useEffect(() => {
    let cancelled = false, attempts = 0;
    let timer: ReturnType<typeof setTimeout>;
    const connect = () => {
      if (cancelled) return;
      catalogReady.current = false;
      dispatch({type:'status', status:attempts ? 'reconnecting' : 'connecting'});
      const socket = new WebSocket(socketUrl()), commands = new BrokerLane();
      ws.current = socket; lane.current = commands;
      timer = setTimeout(() => socket.close(), 12_000);
      socket.onmessage = ({ data }) => {
        if (cancelled || ws.current !== socket || socket.readyState !== WebSocket.OPEN) return;
        let event: ServerEvent;
        try { event = JSON.parse(data); } catch { socket.close(4002, 'Invalid frame'); return; }
        if (event.type === 'ready') {
          if (event.nickname !== user.nickname) { onExpired(); return; }
          attempts = 0; clearTimeout(timer);
        }
        const evidence = commands.receive(event, user.nickname, performance.now());
        if (event.type === 'error') {
          if (evidence.notJoined) dispatch({type:'unjoined', target:evidence.notJoined});
          if (evidence.sendFailed) dispatch({type:'send-failed', message:errorText(event.code)});
          else if (!evidence.notJoined) dispatch({type:'notice', message:errorText(event.code)});
          if (event.code === 'FORBIDDEN') {
            invalidateResources(n => n + 1);
            services.current?.catalog.invalidate();
          }
          if (evidence.reconnect) socket.close(4000, 'Reconcile subscriptions');
          return;
        }
        dispatch({type:'event', event, nickname:user.nickname, confirmSend:!!evidence.sent});
        if (event.type === 'ready' || event.type === 'resync' || event.type === 'directory_changed') {
          invalidateResources(n => n + 1);
          services.current?.catalog.invalidate();
          if (event.type === 'resync') freshHistory(current.current.active);
          if (event.type !== 'directory_changed') window.dispatchEvent(new Event('shifr:resync'));
        } else if (event.type === 'activity_changed') {
          window.dispatchEvent(new CustomEvent('shifr:activity', {detail:event.ids}));
        } else if (evidence.joined) {
          freshHistory(evidence.joined); // Covers a real self-JOIN and a duplicate JOIN's NAMES-only reply, exactly once.
          if (evidence.joined === current.current.active) window.dispatchEvent(new Event('shifr:resync'));
        }
      };
      socket.onerror = () => {}; // Browser hides handshake details; check the authenticated session on close.
      socket.onclose = async () => {
        if (cancelled || ws.current !== socket) return;
        clearTimeout(timer); lane.current = null; catalogReady.current = false; services.current?.history.pause();
        if (current.current.pending) dispatch({type:'send-failed', message:errorText('MESSAGE_TIMEOUT')});
        dispatch({type:'status', status:'reconnecting'});
        try {
          const session = await api<{ user: User }>('/api/auth/me');
          if (cancelled) return;
          if (session.user.id !== user.id) { onExpired(); return; }
          const presence = await api<{ connected: boolean }>('/api/chat/status');
          if (cancelled) return;
          if (presence.connected) {
            dispatch({type:'status', status:'blocked'});
            dispatch({type:'notice', message:errorText('ALREADY_CONNECTED')}); return;
          }
        } catch (error) {
          if (cancelled) return;
          if (error instanceof ApiError && error.status === 401) { onExpired(); return; }
        }
        if (attempts >= 6) { dispatch({type:'status', status:'offline'}); return; }
        timer = setTimeout(connect, Math.min(8000, 1000 * 2 ** attempts++));
      };
    };
    connect();
    return () => {
      cancelled = true; clearTimeout(timer); ws.current?.close(1000, 'View closed'); ws.current = null; lane.current = null;
      services.current?.history.pause();
    };
  }, [user.id, user.nickname, generation, onExpired, dispatch, freshHistory]);

  const pump = useCallback(() => {
    const socket = ws.current, snapshot = current.current, commands = lane.current;
    if (socket?.readyState !== WebSocket.OPEN || snapshot.status !== 'connected' || !commands) return;
    const channels = latest.current?.channels ?? [];
    const rooms = catalogReady.current ? channels.map(c => c.channel).filter(c => snapshot.conversations[c]) : [];
    const step = commands.next(subscribedRooms(rooms, snapshot.active), t => readable(t) && mayPublish(t, channels), performance.now());
    if (!step) return;
    if (step.type === 'send-failed') { dispatch({type:'send-failed', message:errorText(step.code)}); return; }
    if (step.type === 'reconnect') { socket.close(4000, 'Command acknowledgement timed out'); return; }
    try { socket.send(JSON.stringify(step)); } catch { socket.close(); }
  }, [dispatch, readable]);
  useEffect(() => {
    if (state.status !== 'connected') return;
    const timer = setInterval(pump, 300); // Pace membership churn within the gateway's command budget.
    return () => clearInterval(timer);
  }, [state.status, pump]);

  const open = (target: string) => {
    target = target.toLowerCase();
    if (!(target.startsWith('#') ? validChannel(target) : validNickname(target))) return false;
    if (target.startsWith('#') && !latest.current?.channels.some(c => c.channel === target)) {
      dispatch({type:'notice', message:'Этот чат недоступен.'}); return false;
    }
    if (target === user.nickname) { dispatch({type:'notice', message:'Выберите ник другого участника.'}); return false; }
    dispatch({type:'open', target, joined:lane.current?.isJoined(target) ?? false}); return true;
  };
  const leave = (target: string) => { services.current?.history.forget(target); dispatch({type:'remove', target}); };
  const send = (command: Outgoing) => {
    if (ws.current?.readyState !== WebSocket.OPEN || current.current.status !== 'connected') {
      dispatch({type:'notice', message:'Сначала дождитесь подключения к сети.'}); return;
    }
    if (current.current.pending || !lane.current?.enqueue(command)) return;
    dispatch({type:'sending', target:command.target, text:command.text}); pump();
  };
  const sendMessage = () => {
    const {active, drafts} = current.current, text = drafts[active] ?? '';
    if (validMessage(text)) send({type:'message', target:active, text});
  };
  const sendFile = async (file: File) => {
    const target = current.current.active, socket = ws.current;
    if (current.current.pending || uploading || !readable(target) || !mayPublish(target, latest.current?.channels ?? [])) return;
    setUploading(true);
    try {
      const {id} = await uploadFile(file, 'chat', target);
      if (ws.current === socket) send({type:'message', target, text:`Документ: ${file.name.slice(0, 60)}`, attachmentId:id});
    } catch (error) { dispatch({type:'notice', message:error instanceof Error ? error.message : requestError(error)}); }
    finally { setUploading(false); }
  };
  return {state, resourceRevision, dispatch, open, leave, sendMessage, sendFile, uploading, channels:directory?.channels ?? [], departments:directory?.departments ?? [],
    refreshDirectory, directoryUsers:directory?.users.map(u => u.nickname).filter(n => n !== user.nickname) ?? [], loadOlder,
    historyBusy:services.current?.history.busy(state.active) ?? false, hasOlder:!!services.current?.history.cursor(state.active),
    reconnect:() => setGeneration(value => value + 1)};
}
