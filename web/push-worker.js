
async function pushRequest(action, payload, extra = {}) {
  if (!payload.proof) return {};
  const response = await fetch('/api/firebase-bridge', {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({
      action, id: payload.id, kind: payload.kind || 'test',
      expires: payload.expires, proof: payload.proof, noticeKey:payload.noticeKey, ...extra,
    }),
    signal: AbortSignal.timeout(3500),
  });
  if (!response.ok) throw new Error('Push state unavailable');
  return response.json();
}

function smsRow(payload) {
  return payload.kind === 'sms' && payload.messageComplete === true &&
      Number.isFinite(payload.receivedAt) ? {
    id: payload.id, sender: payload.sender ?? null, contact_name: payload.contactName ?? null,
    message: payload.body ?? null, received_at: new Date(payload.receivedAt).toISOString(),
    read_at: payload.readAt ?? null, subscription_id: payload.subscriptionId ?? null,
    sim_label: payload.simLabel ?? null,
  } : undefined;
}

async function broadcastAlert(payload) {
  if (!['sms', 'call'].includes(payload.kind)) return;
  const row = payload.kind==='call'?payload.callRow:smsRow(payload);
  const pages = await self.clients.matchAll({ type: 'window', includeUncontrolled: true });
  for (const page of pages) {
    if (page.visibilityState === 'visible') page.postMessage({
      type: 'sim-bridge-alert', id: payload.id, kind: payload.kind,
      title: payload.title || 'Sim Bridge', backend: payload.backend,
      body: payload.body || (payload.kind === 'sms' ? 'New SMS on Android' : 'Call on Android'), row,
    });
  }
}

self.addEventListener('push', (event) => {
  event.waitUntil((async () => {
    let payload;
    try { payload = event.data.json(); } catch (_) { payload = {}; }
    const { id, kind, body, receivedAt } = payload;
    const sms = kind === 'sms';
    const call = kind === 'call';
    const alert = sms || call;
    // Update an open chat immediately, independently of notification/badge requests.
    const completeAtArrival=!!smsRow(payload);
    const broadcast = sms ? broadcastAlert(payload).catch(() => {}) : null;
    let state = {};
    try { state = await pushRequest('pushState', payload); } catch (_) {}
    if(state.row){
      if(call)payload.callRow=state.row;
      else if(!smsRow(payload)) Object.assign(payload,{sender:state.row.sender,contactName:state.row.contact_name,body:state.row.message,receivedAt:Date.parse(state.row.received_at),subscriptionId:state.row.subscription_id,simLabel:state.row.sim_label,readAt:state.row.read_at,messageComplete:true});
    }
    await savePendingEvent(kind,call?payload.callRow:smsRow(payload),payload.ownerId).catch(()=>{});
    if(sms && !completeAtArrival && smsRow(payload))await broadcastAlert(payload).catch(()=>{});
    let title = payload.title || 'Sim Bridge';
    if (call) {
      const status = state.status || payload.status;
      title = status === 'missed' ? 'Missed call' :
        status==='answered'?'Call answered on Android':status==='declined'?'Call declined on Android':
        status === 'ringing' && Date.now() - receivedAt < 35000 ? 'Incoming call' : 'Call received';
    }
    const badge = Number.isSafeInteger(state.badge) ? state.badge : payload.badge;
    let shown = false;
    let badgeUpdated = false;
    const tasks = [
      self.registration.showNotification(title, {
        body: alert ? body || (sms ? 'New SMS on Android' : 'Call on Android') : `Test notification · ${id}`,
        icon: '/icons/Icon-192.png',
        tag: id,
        renotify: true,
        ...(Number.isFinite(receivedAt) ? { timestamp: receivedAt } : {}),
        data: alert ? { id, kind, backend: payload.backend, title,
          body: body || '', noticeKey:payload.noticeKey, row: call?payload.callRow:smsRow(payload) } : undefined,
      }).then(() => { shown = true; }).catch(() => {}),
      (async () => {
        if (!alert || !Number.isSafeInteger(badge) || badge < 0) return;
        try {
          if (badge === 0) await self.navigator.clearAppBadge?.();
          else if (self.navigator.setAppBadge) await self.navigator.setAppBadge(badge);
          else return;
          badgeUpdated = true;
        } catch (_) {}
      })(),
    ];
    await Promise.all(tasks);
    await (broadcast ?? broadcastAlert({ ...payload, title }).catch(() => {}));
    try { await pushRequest('pushReceipt', payload, { shown, badgeUpdated }); } catch (_) {}
    if (!shown) throw new Error('Notification display failed');
  })());
});

self.addEventListener('notificationclick', (event) => {
  event.notification.close();
  event.waitUntil((async () => {
    const id = event.notification.data?.id;
    const kind = event.notification.data?.kind === 'call' ? 'call' : 'sms';
    const destination = id ? '/?' + kind + '=' + encodeURIComponent(id) : '/';
    const pages = await self.clients.matchAll({ type: 'window', includeUncontrolled: true });
    if (pages.length) {
      const page = await pages[0].focus();
      if (id && page) page.postMessage({
        ...event.notification.data, type: 'sim-bridge-alert', open: true,
      });
      return;
    }
    return self.clients.openWindow(destination);
  })());
});

// A completed push is saved even when the PWA is closed.
async function savePendingEvent(kind,row,ownerId) {
  if(!row||!ownerId||!['sms','call'].includes(kind))return;
  const db=await new Promise((resolve,reject)=>{
    const r=indexedDB.open('sim-bridge-history',2);
    r.onupgradeneeded=()=>{for(const name of ['state','events'])if(!r.result.objectStoreNames.contains(name))r.result.createObjectStore(name);};
    r.onsuccess=()=>resolve(r.result);r.onerror=()=>reject(r.error);
  });
  await new Promise((resolve,reject)=>{
    const tx=db.transaction('events','readwrite');const key=kind+':'+row.id;
    tx.objectStore('events').put({key,version:Date.now()+':'+Math.random(),ownerId,kind,row},key);
    tx.oncomplete=resolve;tx.onerror=()=>reject(tx.error);
  });db.close();
}

const shellPrefix='sim-bridge-shell-';
let shellName;
async function currentShell(){
  if(!shellName){for(const name of (await caches.keys()).filter(key=>key.startsWith(shellPrefix)).reverse()){if(await(await caches.open(name)).match('/__offline_ready__')){shellName=name;break;}}}
  return shellName;
}
self.addEventListener('install',event=>event.waitUntil((async()=>{
  const manifest=await(await fetch('/offline-manifest.json',{cache:'no-store'})).json();
  shellName=shellPrefix+manifest.version;
  const cache=await caches.open(shellName);
  await cache.addAll(manifest.assets.map(url=>new Request(url,{cache:'reload'})));
  await cache.put('/__offline_ready__',new Response('ready'));
  await self.skipWaiting();
})()));
self.addEventListener('activate',event=>event.waitUntil((async()=>{
  const name=await currentShell();
  for(const key of await caches.keys())if(key.startsWith(shellPrefix)&&key!==name)await caches.delete(key);
  await self.clients.claim();
  if(name)for(const page of await self.clients.matchAll({type:'window',includeUncontrolled:true}))page.postMessage({type:'offline-ready'});
})()));
self.addEventListener('message',event=>{
  if(event.data?.type==='cache-status')event.waitUntil((async()=>{
    if(await currentShell())event.source?.postMessage({type:'offline-ready'});
  })());
});
self.addEventListener('fetch',event=>{
  const request=event.request,url=new URL(request.url);
  if(request.method!=='GET'||url.origin!==self.location.origin||url.pathname.startsWith('/api/'))return;
  if(request.mode==='navigate'){
    event.respondWith((async()=>{try{return await fetch(request);}catch(_){
      const name=await currentShell();if(!name)throw _;
      const cache=await caches.open(name);return(await cache.match('/index.html'))??(await cache.match('/'));
    }})());return;
  }
  if(!url.pathname.startsWith('/assets/')&&!url.pathname.startsWith('/icons/')&&!url.pathname.startsWith('/canvaskit/')&&!['/main.dart.js','/flutter_bootstrap.js','/favicon.png','/manifest.json'].includes(url.pathname))return;
  event.respondWith((async()=>{
    const name=await currentShell();if(!name)return fetch(request);
    const cache=await caches.open(name),saved=await cache.match(request);if(saved)return saved;
    const response=await fetch(request);if(response.ok)await cache.put(request,response.clone());return response;
  })());
});
