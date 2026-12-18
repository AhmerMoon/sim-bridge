const uuid = /^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/;
export function normalizeSmsRecipient(number) {
  return number.replace(/^tel:/i,'').replace(/[\s().\-\u200B-\u200F\u202A-\u202E\u2066-\u2069\uFEFF]/g,'')
    .replace(/\uFF0B/g,'+').replace(/[\u0660-\u0669\u06F0-\u06F9]/g,c => String(c.charCodeAt(0)-(c.charCodeAt(0)<=0x669?0x660:0x6f0)));
}
export const smsRecipient = /^(?:[0-9]{3,6}|\+?[0-9]{7,15})$/;
const reply = (body, status = 200) => Response.json(body, { status,
  headers: { 'Cache-Control': 'no-store' } });
export const deviceOutboxActions = new Set(['registerSender', 'pauseSender', 'pollOutbox', 'claimOutgoing', 'outgoingResult']);

export async function handleDeviceOutbox(body, db, uid, device) {
  const root = db.collection('bridges').doc(uid);
  const settings = root.collection('sms_forwarders').doc('settings');
  const records = root.collection('sms_events');
  if (body.action === 'pauseSender') {
    await settings.update({ sending_enabled: false });
    return reply({ enabled: false });
  }
  if (body.action === 'registerSender') {
    if (typeof body.fcmToken !== 'string' || body.fcmToken.length < 40 || body.fcmToken.length > 4096 ||
        !uuid.test(body.simRevision ?? '') || !uuid.test(body.generation ?? '') ||
        !Number.isSafeInteger(body.subscriptionId) || body.subscriptionId < 0) {
      return reply({ error: 'Invalid Android sender registration.' }, 400);
    }
    const sims = body.sims ?? [{ id: body.subscriptionId, label: 'Selected SIM', key: null }];
    if (!Array.isArray(sims) || !sims.length || sims.length > 8 ||
        new Set(sims.map(sim => sim?.id)).size !== sims.length ||
        !sims.some(sim => sim?.id === body.subscriptionId) ||
        sims.some(sim => !Number.isSafeInteger(sim?.id) || sim.id < 0 ||
          typeof sim.label !== 'string' || !sim.label.trim() || sim.label.length > 120 ||
          (sim.key != null && !uuid.test(sim.key)))) {
      return reply({ error: 'Invalid Android SIM list.' }, 400);
    }
    await settings.update({ sender_sims: sims.map(({id, label, key}) => ({id, label, key: key ?? null})), fcm_token: body.fcmToken, sending_enabled: true,
      sim_revision: body.simRevision, device_generation: body.generation,
      subscription_id: body.subscriptionId, registered_at: new Date().toISOString() });
    return reply({ enabled: true });
  }
  if (body.action !== 'outgoingResult' && (!device.sending_enabled || body.simRevision !== device.sim_revision || body.generation !== device.device_generation)) {
    return reply({ error: 'SMS sending is disabled or the selected SIM has changed.' }, 409);
  }
  if (body.action === 'pollOutbox') {
    const result = await records.where('outgoing_status', 'in', ['queued', 'sending']).limit(20).get();
    const commands = [];
    for (const doc of result.docs) {
      const row = doc.data();
      if (row.direction !== 'outgoing') continue;
      if ((row.outgoing_status === 'queued' && row.expires_at < Date.now()) ||
          (row.outgoing_status === 'sending' && row.claimed_at < Date.now() - 600000)) {
        await db.runTransaction(async tx => {
          const current = await tx.get(doc.ref);
          if (current.data()?.outgoing_status !== row.outgoing_status) return;
          tx.update(doc.ref, row.outgoing_status === 'queued'
            ? { outgoing_status: 'failed', updated_at:new Date().toISOString(), send_error: 'Expired before Android could send.' }
            : { outgoing_status: 'unknown', updated_at:new Date().toISOString(), send_error: 'Android has not confirmed the result. It will not be sent again automatically.' });
        });
      } else commands.push({ id: row.id, status: row.outgoing_status });
    }
    return reply({ commands });
  }
  if (!uuid.test(body.id ?? '') || !uuid.test(body.claimId ?? '')) return reply({ error: 'Invalid outgoing request.' }, 400);
  const ref = records.doc(body.id);
  if (body.action === 'claimOutgoing') {
    const result = await db.runTransaction(async tx => {
      const current = await tx.get(ref);
      const row = current.data();
      if (!row || row.direction !== 'outgoing') return { claimed: false };
      if (row.outgoing_status === 'sending') {
        if (row.expires_at < Date.now()) return { claimed: false };
        return row.claim_id === body.claimId ? { claimed: true, command: row } : { claimed: false };
      }
      if (row.outgoing_status !== 'queued') return { claimed: false };
      if (row.expires_at < Date.now() || row.sender_sim_revision !== device.sim_revision || row.sender_generation !== device.device_generation ||
          (row.sender_subscription_id != null && !(device.sender_sims ?? []).some(sim => sim.id === row.sender_subscription_id && sim.key === row.sender_sim_key))) {
        tx.update(ref, { outgoing_status: 'failed', updated_at:new Date().toISOString(), send_error: 'Expired or the sending SIM/device changed.' });
        return { claimed: false };
      }
      tx.update(ref, { outgoing_status: 'sending', updated_at:new Date().toISOString(), claim_id: body.claimId, claimed_at: Date.now() });
      return { claimed: true, command: row };
    });
    return reply(result);
  }
  if (body.action === 'outgoingResult') {
    if (!['sent', 'failed', 'unknown'].includes(body.status) ||
        (body.error != null && (typeof body.error !== 'string' || body.error.length > 180))) {
      return reply({ error: 'Invalid SMS result.' }, 400);
    }
    await db.runTransaction(async tx => {
      const row = (await tx.get(ref)).data();
      if (!row || row.direction !== 'outgoing' || row.claim_id !== body.claimId ||
          !['sending', 'unknown'].includes(row.outgoing_status)) return;
      tx.update(ref, { outgoing_status: body.status, updated_at:new Date().toISOString(), send_error: body.error ?? null,
        ...(body.status === 'sent' ? { sent_at: new Date().toISOString() } : {}) });
    });
    return reply({ recorded: true });
  }
  return reply({ error: 'Unknown sender action.' }, 400);
}

export async function queueOutgoing(body, db, uid, wakeAndroid) {
  const number = typeof body.number === 'string' ? normalizeSmsRecipient(body.number) : '';
  if (!uuid.test(body.id ?? '') || !smsRecipient.test(number) ||
      typeof body.message !== 'string' || !body.message.trim() || body.message.length > 1600 ||
      (body.subscriptionId != null && (!Number.isSafeInteger(body.subscriptionId) || body.subscriptionId < 0)) ||
      (body.contactName != null && (typeof body.contactName !== 'string' || body.contactName.length > 120))) {
    return reply({ error: 'Enter a phone number or short code and a message of up to 1600 characters.' }, 400);
  }
  const root = db.collection('bridges').doc(uid), ref = root.collection('sms_events').doc(body.id);
  const result = await db.runTransaction(async tx => {
    const existing = await tx.get(ref);
    if (existing.exists) {
      const row = existing.data();
      return row.direction === 'outgoing' && row.sender === number && row.message === body.message &&
          (body.subscriptionId == null || row.sender_subscription_id === body.subscriptionId)
        ? { row } : { error: 'This request ID already belongs to another message.', status: 409 };
    }
    const device = (await tx.get(root.collection('sms_forwarders').doc('settings'))).data();
    if (!device?.sending_enabled || !device.fcm_token || !device.sim_revision || !device.device_generation) {
      return { error: 'Enable Send SMS from iPhone in Sim Bridge Settings on Realme first.', status: 409 };
    }
    const subscriptionId = body.subscriptionId ?? device.subscription_id;
    const sim = (device.sender_sims ?? [{id: device.subscription_id, label: 'Selected SIM', key: null}])
      .find(sim => sim.id === subscriptionId);
    if (!sim) return { error: 'That SIM is no longer available on Android. Refresh to update the SIM list.', status: 409 };
    const now = new Date().toISOString();
    const row = { id: body.id, owner_id: uid, sender: number, contact_name: body.contactName ?? null,
      message: body.message, received_at: now, updated_at:now, read_at: now, notified_at: now,
      direction: 'outgoing', outgoing_status: 'queued', queued_at: now, expires_at: Date.now() + 3600000,
      sender_subscription_id: sim.id, sender_sim_label: sim.label, sender_sim_key: sim.key ?? null,
      sender_sim_revision: device.sim_revision, sender_generation: device.device_generation };
    tx.create(ref, row);
    return { row };
  });
  if (result.error) return reply({ error: result.error }, result.status);
  let wakeAccepted = false;
  if (result.row.outgoing_status === 'queued') {
    const device = (await root.collection('sms_forwarders').doc('settings').get()).data();
    try { await wakeAndroid(device.fcm_token); wakeAccepted = true; }
    catch (error) { console.warn('Android SMS wake-up pending', error.code || error.name); }
  }
  return reply({ row: result.row, wakeAccepted });
}
