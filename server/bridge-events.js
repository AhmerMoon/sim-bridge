import { normalizeSmsRecipient, smsRecipient } from './sms-outbox.js';
import webPush from 'web-push';
import { createHash, createHmac } from 'node:crypto';

const eventId = /^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/;
const callStates = new Set(['ringing', 'answered', 'missed', 'declined', 'ended']);
const reply = (body, status = 200) => Response.json(body, { status,
  headers: { 'Cache-Control': 'no-store' } });
export const tokenHash = token => createHash('sha256').update(token).digest('hex');

export function appleSubscription(subscription) {
  const { endpoint, keys } = subscription ?? {};
  if (typeof endpoint !== 'string' || endpoint.length > 2048) return null;
  const url = URL.parse(endpoint);
  if (!url || url.protocol !== 'https:' || url.port || url.username || url.password ||
      !url.hostname.endsWith('.push.apple.com')) return null;
  if (typeof keys?.p256dh !== 'string' || !/^[\w-]{87}$/.test(keys.p256dh) ||
      typeof keys.auth !== 'string' || !/^[\w-]{22}$/.test(keys.auth)) return null;
  return { endpoint, keys: { p256dh: keys.p256dh, auth: keys.auth } };
}

export function pushProof(id, kind, expires, ownerId) {
  return createHmac('sha256', process.env.VAPID_PRIVATE_KEY)
    .update([ownerId, id, kind, expires].join('|')).digest('base64url');
}

export async function sendPush(subscription, payload, TTL, ownerId) {
  const expires = Date.now() + (TTL + 86400) * 1000;
  const proof = pushProof(payload.id, payload.kind ?? 'test', expires, ownerId);
  await webPush.sendNotification(subscription, JSON.stringify({ ...payload, expires, proof, ownerId, backend: 'firebase' }), {
    TTL, urgency: 'high', timeout: 8000,
    topic: tokenHash(payload.kind + '|' + payload.id).slice(0,32),
    vapidDetails: { subject: process.env.VAPID_SUBJECT, publicKey: process.env.VAPID_PUBLIC_KEY,
      privateKey: process.env.VAPID_PRIVATE_KEY },
  });
  console.info('Push accepted by service', JSON.stringify({ id: payload.id,
    kind: payload.kind || 'test', backend: 'firebase', status: payload.status, ttl: TTL,
    eventAgeMs: Number.isFinite(payload.receivedAt) ? Math.max(0, Date.now() - payload.receivedAt) : undefined }));
}

export function createEventStore(db, ownerId) {
  const root = db.collection('bridges').doc(ownerId);
  const ref = (table, id) => root.collection(table).doc(id);
  return {
    ownerId, ref,
    async get(table, id) { return (await ref(table, id).get()).data(); },
    async createSms(data) {
      try { await ref('sms_events', data.id).create({ read_at: null, notified_at: null, notification_pending:true, updated_at:new Date().toISOString(), ...data }); }
      catch (error) { if (error.code !== 6) throw error; }
    },
    async saveCall(data) {
      const record = ref('call_events', data.id);
      await db.runTransaction(async tx => {
        const current = await tx.get(record);
        if (!current.exists) {
          tx.create(record, { read_at: null, incoming_notified_at: null, missed_notified_at: null, completed_notified_at:null, notification_pending:true, updated_at:new Date().toISOString(), ...data });
        } else if (data.status !== 'ringing' && ['ringing', 'ended'].includes(current.data().status)) {
          tx.update(record, { status: data.status, duration_seconds: data.duration_seconds, notification_pending:true, updated_at:new Date().toISOString(),
            ...(data.number ? { number: data.number } : {}),
            ...(data.contact_name ? { contact_name: data.contact_name } : {}),
            ...(data.status === 'missed' ? { read_at: null } : {}) });
        }
      });
    },
    async claim(table, id, column, status, retry = false) {
      return db.runTransaction(async tx => {
        const record = ref(table, id);
        const event = (await tx.get(record)).data();
        if (!event) throw new Error('Event missing');
        if (retry && (event.read_at || event.receipts?.[column] || event.last_push_at > Date.now()-60000)) return {notified:true};
        if (event[column] && !retry) return { notified: true };
        if (status && event.status !== status) return { notified: true };
        const lease = `${column}_lease`;
        if (event[lease] > Date.now()) return { notified: false };
        tx.update(record, { [lease]: Date.now() + 30000 });
        return { event };
      });
    },
    async finish(table, id, column, success) {
      await ref(table, id).update({ [`${column}_lease`]: 0, last_push_at:Date.now(),
        ...(success ? { [column]: new Date().toISOString() } : {}) });
    },
    async receipt(table,id,column) {
      const record=ref(table,id);
      await db.runTransaction(async tx=>{
        const event=(await tx.get(record)).data();if(!event)return;
        const wanted=table==='sms_events'?'notified_at':callNotice(event.status);
        const key=column??wanted;
        if(!['notified_at','incoming_notified_at','missed_notified_at','completed_notified_at'].includes(key))return;
        tx.update(record,{receipts:{...(event.receipts??{}),[key]:new Date().toISOString()},
          ...(key===wanted?{notification_pending:false}:{})});
      });
    },
    async subscription() {
      return appleSubscription((await ref('push_subscriptions', 'settings').get()).data()?.subscription);
    },
    async badge() {
      const results = await Promise.allSettled(['sms_events', 'call_events'].map(async table =>
        (await root.collection(table).where('read_at', '==', null).count().get()).data().count));
      const counts = results.filter(result => result.status === 'fulfilled').map(result => result.value);
      return counts.length ? counts.reduce((sum, count) => sum + count, 0) : undefined;
    },
  };
}

function validEvent(id, receivedAt) {
  return typeof id === 'string' && eventId.test(id) && Number.isSafeInteger(receivedAt) &&
    receivedAt >= 0 && receivedAt <= 253402300799999;
}
const validText = (text, max) => text == null || (typeof text === 'string' && text.length <= max);

async function notify(store, table, id, column, payload, status, retry = false) {
  const subscription = await store.subscription();
  if (!subscription) return reply({ stored: true, notified: false });
  if(retry) {
    const event=await store.get(table,id);
    if(!event || event.read_at || event.receipts?.[column]) return reply({stored:true,notified:true});
    if(event.last_push_at > Date.now()-60000) return reply({stored:true,notified:false});
  }
  const claimed = await store.claim(table, id, column, status, retry);
  if (!claimed.event) return reply({ stored: true, notified: claimed.notified });
  try {
    const notification = { ...payload(claimed.event), noticeKey:column, badge: await store.badge() };
    if (notification.body && Buffer.byteLength(JSON.stringify(notification)) > 3500) {
      notification.messageComplete = false;
      let characters = Array.from(notification.body);
      do {
        characters = characters.slice(0, Math.floor(characters.length * 0.8));
        notification.body = characters.join('') + '...';
      } while (characters.length && Buffer.byteLength(JSON.stringify(notification)) > 3500);
    }
    await sendPush(subscription, notification, 604800, store.ownerId);
    await store.finish(table, id, column, true);
    return reply({ stored: true, notified: true });
  } catch (error) {
    await store.finish(table, id, column, false);
    if ([404, 410].includes(error.statusCode)) return reply({ stored: true, notified: false });
    throw error;
  }
}

export async function recordSms(body, store) {
  const { id, receivedAt, sender, message, contactName, subscriptionId, simLabel } = body;
  if (!validEvent(id, receivedAt) || !validText(sender, 64) || !validText(message, 1600) || !validText(contactName, 120) || !validText(simLabel, 120) ||
      (subscriptionId != null && (!Number.isSafeInteger(subscriptionId) || subscriptionId < 0))) {
    return reply({ error: 'Invalid SMS event.' }, 400);
  }
  await store.createSms({ id, owner_id: store.ownerId, received_at: new Date(receivedAt).toISOString(),
    subscription_id: subscriptionId ?? null, sim_label: simLabel ?? null,
    sender: message ? (typeof sender === 'string' && smsRecipient.test(normalizeSmsRecipient(sender)) ? normalizeSmsRecipient(sender) : sender ?? null) : null, message: message ?? null,
    contact_name: message ? contactName ?? null : null });
  return notifySms(store,id);
}

export async function recordCall(body, store) {
  const { id, receivedAt, number, contactName, status, durationSeconds } = body;
  if (!validEvent(id, receivedAt) || !callStates.has(status) || !validText(number, 64) || !validText(contactName, 120) ||
      (durationSeconds != null && (!Number.isSafeInteger(durationSeconds) || durationSeconds < 0 || durationSeconds > 2147483647))) {
    return reply({ error: 'Invalid call event.' }, 400);
  }
  await store.saveCall({ id, owner_id: store.ownerId, started_at: new Date(receivedAt).toISOString(),
    number: number ?? null, contact_name: contactName ?? null, status, duration_seconds: durationSeconds ?? null });
  return notifyCall(store,id,status);
}

const callNotice=status=>status==='ringing'?'incoming_notified_at':status==='missed'?'missed_notified_at':'completed_notified_at';
function notifySms(store,id,retry=false) {
  return notify(store,'sms_events',id,'notified_at',event=>({
    id,kind:'sms',receivedAt:Date.parse(event.received_at),sender:event.sender,contactName:event.contact_name,
    subscriptionId:event.subscription_id??null,simLabel:event.sim_label??null,readAt:event.read_at??null,messageComplete:true,
    ...(event.message?{title:event.contact_name||event.sender||'Sim Bridge',body:event.message}:{}),
  }),undefined,retry);
}
function notifyCall(store,id,status,retry=false) {
  return notify(store,'call_events',id,callNotice(status),event=>{
    const caller=event.contact_name||event.number||'Unknown number';
    const at=Date.parse(event.started_at);
    return {id,kind:'call',status:event.status,receivedAt:at,callRow:{id,number:event.number,contact_name:event.contact_name,started_at:event.started_at,status:event.status,duration_seconds:event.duration_seconds,read_at:event.read_at},
      title:event.status==='missed'?'Missed call':event.status==='answered'?'Call answered on Android':
        event.status==='declined'?'Call declined on Android':event.status==='ringing'&&Date.now()-at<35000?'Incoming call':'Call received',
      body:(event.contact_name&&event.number?`${caller} | ${event.number}`:caller)+
        (event.status==='answered'&&event.duration_seconds!=null?` | ${event.duration_seconds}s`:''),
    };
  },status,retry);
}

export async function retryNotifications(db,uid) {
  const store=createEventStore(db,uid),root=db.collection('bridges').doc(uid);
  const pending=await Promise.all(['sms_events','call_events'].map(async table=>({table,
    docs:(await root.collection(table).where('notification_pending','==',true).limit(20).get()).docs})));
  const tasks=[];
  for(const {table,docs} of pending)for(const doc of docs){
    const row=doc.data();
    if(row.read_at || Date.parse(row.received_at??row.started_at)<Date.now()-7*86400000){
      await doc.ref.update({notification_pending:false});continue;
    }
    if(row.last_push_at>Date.now()-60000 || tasks.length>=5)continue;
    tasks.push(table==='sms_events'?notifySms(store,row.id,true):notifyCall(store,row.id,row.status,true));
  }
  await Promise.all(tasks);
  return reply({retried:tasks.length});
}
