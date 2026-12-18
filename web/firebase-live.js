import { initializeApp, getApps } from 'https://www.gstatic.com/firebasejs/12.19.0/firebase-app.js';
import { getAuth, setPersistence, inMemoryPersistence, signInWithCustomToken, signOut } from 'https://www.gstatic.com/firebasejs/12.19.0/firebase-auth.js';
import { initializeFirestore, collection, query, where, orderBy, documentId, limit, onSnapshot } from 'https://www.gstatic.com/firebasejs/12.19.0/firebase-firestore.js';

let unsubscribers = [];
let auth;
let db;
let session = 0;
export async function stop() {
  session++;
  for (const unsubscribe of unsubscribers) unsubscribe();
  unsubscribers = [];
  if (auth) await signOut(auth).catch(() => {});
}
export async function start(config, emit) {
  const current = session + 1;
  await stop();
  if (current !== session) return;
  const app = getApps().find(app => app.name === 'sim-bridge-live') ?? initializeApp({
    apiKey:config.apiKey,projectId:config.projectId,authDomain:config.projectId+'.firebaseapp.com',
  },'sim-bridge-live');
  auth = getAuth(app);
  await setPersistence(auth,inMemoryPersistence);
  if (current !== session) return;
  await signInWithCustomToken(auth,config.token);
  if (current !== session) return;
  // WebKit may suspend streaming fetches. The SDK's long-poll transport keeps
  // the same real-time listener and reconnects automatically after suspension.
  db ??= initializeFirestore(app,{experimentalForceLongPolling:true});
  const ready = new Set();
  for (const table of ['sms_events','call_events']) {
    let initial = true;
    const since = new Date((Date.parse(config.since) || Date.now())-120000).toISOString();
    const q = query(collection(db,'bridges',config.uid,table),
      where('updated_at','>=',since),orderBy('updated_at','desc'),
      orderBy(documentId(),'desc'),limit(200));
    unsubscribers.push(onSnapshot(q,{includeMetadataChanges:true},snapshot => {
      if (current !== session) return;
      if (!snapshot.metadata.fromCache) {
        ready.add(table);
        if (ready.size === 2) emit(JSON.stringify({type:'live-status',connected:true}));
      } else {
        ready.delete(table);
        emit(JSON.stringify({type:'live-status',connected:false,retry:false}));
      }
      const changes = snapshot.docChanges().filter(change => change.type !== 'removed');
      if (initial || changes.length) emit(JSON.stringify({type:'live-data',table,initial,
        size:snapshot.size,rows:changes.map(change => ({...change.doc.data(),id:change.doc.id}))}));
      initial = false;
    },error => {
      if (current === session) {
        session++;
        for (const unsubscribe of unsubscribers) unsubscribe();
        unsubscribers=[];
        emit(JSON.stringify({type:'live-status',connected:false,code:error.code}));
      }
    }));
  }
}

