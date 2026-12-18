import { createLiveToken } from '../server/live-session.js';
import { cert, getApps, initializeApp } from 'firebase-admin/app';
import { getFirestore, FieldPath } from 'firebase-admin/firestore';
import { randomBytes, randomUUID, timingSafeEqual } from 'node:crypto';
import { appleSubscription, tokenHash, pushProof, sendPush, recordSms, recordCall, retryNotifications, createEventStore } from '../server/bridge-events.js';
import { deviceOutboxActions, handleDeviceOutbox, queueOutgoing, normalizeSmsRecipient, smsRecipient } from '../server/sms-outbox.js';

const owner = process.env.FIREBASE_OWNER_UID;
const eventId = /^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/;
const reply = (body, status = 200, headers = {}) => Response.json(body, {
  status, headers: { 'Cache-Control': 'no-store', ...headers },
});

function admin() {
  let app = getApps().find(app => app.name === 'sim-bridge');
  if (!app) {
    const account = JSON.parse(process.env.FIREBASE_SERVICE_ACCOUNT_JSON);
    if (account.project_id !== 'sim-bridge-28704') throw new Error('Wrong Firebase project');
    app = initializeApp({ credential: cert(account) }, 'sim-bridge');
  }
  const auth = {
    async verifyIdToken(token) {
      const claims = JSON.parse(Buffer.from(token.split('.')[1], 'base64url').toString('utf8'));
      if (claims.aud !== 'sim-bridge-28704' || claims.iss !== 'https://securetoken.google.com/sim-bridge-28704') {
        throw new Error('Wrong Firebase token project');
      }
      const response = await fetch('https://identitytoolkit.googleapis.com/v1/accounts:lookup?key=AIzaSyA6zw1_Cwu6XZYwt_U8ZuuIepcdQNoklYI', {
        method: 'POST', headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ idToken: token }), signal: AbortSignal.timeout(8000),
      });
      if (!response.ok) throw new Error('Invalid Firebase session');
      const uid = (await response.json()).users?.[0]?.localId;
      if (!uid || uid !== claims.sub) throw new Error('Invalid Firebase user');
      return { uid };
    },
  };
  const wakeAndroid = async token => {
    const access = await app.options.credential.getAccessToken();
    const response = await fetch('https://fcm.googleapis.com/v1/projects/sim-bridge-28704/messages:send', {
      method: 'POST', headers: { Authorization: `Bearer ${access.access_token}`, 'Content-Type': 'application/json' },
      body: JSON.stringify({ message: { token, data: { kind: 'outbox' },
        android: { priority: 'HIGH', ttl: '3600s', collapse_key: 'simbridge-outbox' } } }),
      signal: AbortSignal.timeout(8000),
    });
    if (!response.ok) { const error = new Error('FCM unavailable'); error.code = response.status; throw error; }
  };
  return { auth, db: getFirestore(app), wakeAndroid };
}

export async function handleFirebaseBridge(request, { db, auth, wakeAndroid }, uid = owner) {
  let body;
  try {
    const raw = await request.text();
    if (raw.length > 250000) return reply({ error: 'Request too large.' }, 413);
    body = JSON.parse(raw);
  } catch { return reply({ error: 'Expected JSON.' }, 400); }
  const store = createEventStore(db, uid);
  const action = body?.action;
  if (['pushState', 'pushReceipt'].includes(action)) {
    const { id, kind, expires, proof } = body;
    if (typeof id !== 'string' || !eventId.test(id) || !['sms', 'call', 'test'].includes(kind) ||
        !Number.isSafeInteger(expires) || expires < Date.now() || expires > Date.now() + 9 * 86400000 ||
        typeof proof !== 'string' || !/^[\w-]{43}$/.test(proof) ||
        !timingSafeEqual(Buffer.from(proof), Buffer.from(pushProof(id, kind, expires, uid)))) {
      return reply({ error: 'Invalid notification proof.' }, 401);
    }
    if (action === 'pushReceipt') {
      if(body.shown===true && kind!=='test')await store.receipt(kind==='sms'?'sms_events':'call_events',id,body.noticeKey);
      console.info('Firebase PWA receipt', JSON.stringify({ id, kind,
        shown: body.shown === true, badgeUpdated: body.badgeUpdated === true }));
      return reply({ received: true });
    }
    const badge = await store.badge();
    const event=kind==='test'?null:(await store.ref(kind==='call'?'call_events':'sms_events',id).get()).data();
    const row=event?(kind==='call'?{id,number:event.number,contact_name:event.contact_name,started_at:event.started_at,status:event.status,duration_seconds:event.duration_seconds,read_at:event.read_at}:{id,sender:event.sender,contact_name:event.contact_name,message:event.message,received_at:event.received_at,subscription_id:event.subscription_id??null,sim_label:event.sim_label??null,read_at:event.read_at}):undefined;
    return reply({badge,status:event?.status,row});
  }
  const authorization = request.headers.get('authorization');
  if (!authorization?.startsWith('Bearer ') || authorization.length > 10000) return reply({ error: 'Sign in first.' }, 401);
  const token = authorization.slice(7);
  if (action === 'sms' || action === 'call' || (action==='retryNotifications' && /^[\w-]{43}$/.test(token)) || deviceOutboxActions.has(action)) {
    if (!/^[\w-]{43}$/.test(token)) return reply({ error: 'Invalid device token.' }, 401);
    const device = await db.doc(`bridges/${uid}/sms_forwarders/settings`).get();
    const hash = device.data()?.token_hash;
    if (typeof hash !== 'string' || hash.length !== 64 ||
        !timingSafeEqual(Buffer.from(hash), Buffer.from(tokenHash(token)))) {
      return reply({ error: 'Forwarding device is not registered.' }, 401);
    }
    if(action==='retryNotifications')return retryNotifications(db,uid);
    if (deviceOutboxActions.has(action)) {
      const response = await handleDeviceOutbox(body, db, uid, device.data());
      if (action === 'registerSender' && response.ok &&
          (!device.data().sending_enabled || device.data().fcm_token !== body.fcmToken)) {
        // A content-free wake-up checks the return path on first registration.
        // Further registrations do not ping again, so this cannot loop.
        try { await wakeAndroid(body.fcmToken); console.info('Android sender wake-up accepted'); }
        catch (error) { console.warn('Android sender wake-up pending', error.code || error.name); }
      }
      return response;
    }
    return action === 'sms' ? recordSms(body, store) : recordCall(body, store);
  }
  let user;
  try { user = await auth.verifyIdToken(token); }
  catch { return reply({ error: 'Firebase session expired. Sign in again.' }, 401); }
  if (action === 'profile') {
    if (typeof body.name !== 'string' || !body.name.trim() || body.name.length > 120 ||
        typeof body.phone !== 'string' || !/^[+0-9 ()-]{10,20}$/.test(body.phone)) {
      return reply({ error: 'Enter a valid name and mobile number.' }, 400);
    }
    await db.collection('profiles').doc(user.uid).set({ name: body.name.trim(),
      phone: body.phone.trim(), updated_at: new Date().toISOString() }, { merge: true });
    return reply({ registered: true });
  }
  if (user.uid !== uid) return reply({ error: 'Use the Sim Bridge owner Firebase account.' }, 403);
  const root = db.collection('bridges').doc(uid);
  if(action==='retryNotifications')return retryNotifications(db,uid);
  if(action==='sync'){
    const {table,since,cursor}=body;
    if(!['sms_events','call_events'].includes(table)||
        (since!=null&&(typeof since!=='string'||!Number.isFinite(Date.parse(since))))||
        (cursor!=null&&(!eventId.test(cursor.id??'') || (since!=null&&!Number.isFinite(Date.parse(cursor.at))))))return reply({error:'Invalid sync cursor.'},400);
    const serverTime=new Date().toISOString();
    let query=root.collection(table);
    if(since!=null){
      query=query.where('updated_at','>=',new Date(Date.parse(since)-120000).toISOString()).orderBy('updated_at','asc').orderBy(FieldPath.documentId(),'asc');
      if(cursor)query=query.startAfter(cursor.at,cursor.id);
    }else{
      query=query.orderBy(FieldPath.documentId(),'asc');if(cursor)query=query.startAfter(cursor.id);
    }
    const docs=(await query.limit(100).get()).docs,rows=docs.map(doc=>({...doc.data(),id:doc.id??doc.data().id}));
    const last=rows.at(-1);
    return reply({rows,more:rows.length===100,serverTime,cursor:last?{id:last.id,...(since!=null?{at:last.updated_at}:{})}:null});
  }
  if (action === 'outgoingStatus') {
    if (!Array.isArray(body.ids) || body.ids.length > 20 || body.ids.some(id => typeof id !== 'string' || !eventId.test(id))) {
      return reply({ error: 'Invalid outgoing status request.' }, 400);
    }
    const docs = await Promise.all(body.ids.map(id => root.collection('sms_events').doc(id).get()));
    return reply({ rows: docs.filter(doc => doc.exists && doc.data().direction === 'outgoing').map(doc => doc.data()) });
  }
  if (action === 'liveSession') {
    return reply({token:createLiveToken(uid),uid,projectId:'sim-bridge-28704',
      apiKey:'AIzaSyA6zw1_Cwu6XZYwt_U8ZuuIepcdQNoklYI'});
  }
  if (action === 'senderOptions') {
    const device = (await root.collection('sms_forwarders').doc('settings').get()).data();
    return reply({ enabled: device?.sending_enabled === true,
      defaultSubscriptionId: device?.subscription_id ?? null,
      sims: device?.sending_enabled ? (device.sender_sims ?? [{id: device.subscription_id, label: 'Selected SIM'}])
        .map(({id, label}) => ({id, label})) : [] });
  }
  if (action === 'sendSms') return queueOutgoing(body, db, uid, wakeAndroid);
  if (action === 'pauseSending') {
    await root.collection('sms_forwarders').doc('settings').set({ sending_enabled: false }, { merge: true });
    return reply({ enabled: false });
  }
  if (action === 'subscribe') {
    const subscription = appleSubscription(body.subscription);
    if (!subscription) return reply({ error: 'Enable notifications from the iPhone Home Screen app.' }, 400);
    await root.collection('push_subscriptions').doc('settings').set({ subscription });
    return reply({ enabled: true });
  }
  if (action === 'enableSms') {
    if (!await store.subscription()) return reply({ error: 'Enable Firebase notifications on the iPhone first.' }, 409);
    const token = randomBytes(32).toString('base64url');
    await root.collection('sms_forwarders').doc('settings').set({ token_hash: tokenHash(token) });
    return reply({ token });
  }
  if (action === 'disableSms') {
    await root.collection('sms_forwarders').doc('settings').delete();
    return reply({ enabled: false });
  }
  if (action === 'list') {
    const { table, offset = 0, sender, id } = body;
    if (!['sms_events', 'call_events'].includes(table) ||
        !Number.isSafeInteger(offset) || offset < 0 || offset > 100000 ||
        (id != null && (typeof id !== 'string' || !eventId.test(id))) ||
        (sender != null && (typeof sender !== 'string' || sender.length > 64))) {
      return reply({ error: 'Invalid history request.' }, 400);
    }
    if (id) {
      const doc = await root.collection(table).doc(id).get();
      return reply({ rows: doc.exists ? [doc.data()] : [] });
    }
    let query = root.collection(table);
    // Sender filtering uses its single-field index; sorting locally avoids
    // requiring additional index setup for this small personal bridge.
    if (Object.hasOwn(body, 'sender')) {
      const variants = [...new Set([sender ?? null, ...(typeof sender === 'string' && smsRecipient.test(normalizeSmsRecipient(sender)) ? [normalizeSmsRecipient(sender)] : [])])];
      const result = await query.where('sender', variants.length === 1 ? '==' : 'in', variants.length === 1 ? variants[0] : variants).limit(5000).get();
      const rows = result.docs.map(doc => doc.data()).sort((a, b) =>
        b.received_at.localeCompare(a.received_at) || b.id.localeCompare(a.id));
      return reply({ rows: rows.slice(offset, offset + 50) });
    }
    const field = table === 'sms_events' ? 'received_at' : 'started_at';
    const result = await query.orderBy(field, 'desc').orderBy(FieldPath.documentId(), 'desc')
      .offset(offset).limit(50).get();
    return reply({ rows: result.docs.map(doc => doc.data()) });
  }
  if (action === 'counts') {
    const [sms, calls] = await Promise.all([
      root.collection('sms_events').where('read_at', '==', null).get(),
      root.collection('call_events').where('read_at', '==', null).count().get(),
    ]);
    const bySender = Object.create(null);
    for (const doc of sms.docs) { const raw = doc.data().sender ?? ''; const sender = smsRecipient.test(normalizeSmsRecipient(raw)) ? normalizeSmsRecipient(raw) : raw; bySender[sender] = (bySender[sender] ?? 0) + 1; }
    return reply({ sms: sms.docs.length, calls: calls.data().count, bySender });
  }
  if (action === 'read') {
    const { table, ids, status } = body;
    if (!['sms_events', 'call_events'].includes(table) || !Array.isArray(ids) || ids.length > 100 ||
        ids.some(id => typeof id !== 'string' || !eventId.test(id))) return reply({ error: 'Invalid read request.' }, 400);
    await db.runTransaction(async tx => {
      const docs = await Promise.all(ids.map(id => tx.get(root.collection(table).doc(id))));
      for (const doc of docs) {
        if (doc.exists && (!status || doc.data().status === status)) tx.update(doc.ref, { read_at: new Date().toISOString(), updated_at:new Date().toISOString(), notification_pending:false });
      }
    });
    return reply({ read: true });
  }
  if (action === 'test') {
    const subscription = await store.subscription();
    if (!subscription) return reply({ error: 'Enable notifications on the iPhone first.' }, 409);
    const id = randomUUID();
    await root.collection('test_events').doc(id).set({ id, created_at: new Date().toISOString() });
    try { await sendPush(subscription, { id, kind: 'test', title: 'Sim Bridge' }, 300, uid); }
    catch (error) {
      if ([404, 410].includes(error.statusCode)) return reply({ error: 'iPhone subscription expired. Enable notifications again.' }, 409);
      throw error;
    }
    return reply({ id: id.slice(0, 8), accepted: true });
  }
  return reply({ error: 'Unknown Firebase action.' }, 400);
}

export default {
  async fetch(request) {
    const ready = Boolean(owner && process.env.FIREBASE_SERVICE_ACCOUNT_JSON && process.env.VAPID_PRIVATE_KEY && process.env.VAPID_PUBLIC_KEY && process.env.VAPID_SUBJECT);
    if (request.method === 'GET') return reply({ ready, backend: 'firebase', projectId: 'sim-bridge-28704',
      apiKey: 'AIzaSyA6zw1_Cwu6XZYwt_U8ZuuIepcdQNoklYI', vapidPublicKey: process.env.VAPID_PUBLIC_KEY });
    if (request.method !== 'POST') return reply({ error: 'Method not allowed.' }, 405);
    if (!ready) return reply({ error: 'Firebase bridge server setup is pending.' }, 503);
    try { return await handleFirebaseBridge(request, admin()); }
    catch (error) {
      console.error('Firebase bridge failed', error.code || error.name);
      return reply({ error: 'Firebase bridge request failed. Please retry.' }, 502);
    }
  },
};
