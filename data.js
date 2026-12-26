import { createClient } from 'https://esm.sh/@supabase/supabase-js@2';
import { SUPABASE_URL as RAW_SUPABASE_URL, SUPABASE_ANON_KEY } from './config.js';

// Defensive normalization: strip any accidental /rest/v1 (or trailing slashes) suffix
// that would double the API path the Supabase client already appends.
const SUPABASE_URL = (RAW_SUPABASE_URL || '')
  .trim()
  .replace(/\/rest\/v1\/?$/i, '')
  .replace(/\/+$/, '');

export const supabase = (SUPABASE_URL && SUPABASE_ANON_KEY)
  ? createClient(SUPABASE_URL, SUPABASE_ANON_KEY, {
      auth: { persistSession: true, autoRefreshToken: true, detectSessionInUrl: false },
    })
  : null;

export function isConfigured(){
  return !!(SUPABASE_URL && SUPABASE_ANON_KEY);
}

export let db = null;

export function setDb(value){
  db = value;
}

async function currentUserId(){
  if (!supabase) throw new Error('Supabase is not configured.');
  const { data: { user }, error } = await supabase.auth.getUser();
  if (error || !user) throw new Error('You are not signed in.');
  return user.id;
}

const DB_TO_APP_PROFILE = (r) => ({
  name: r.display_name || 'friend',
  notifyEnabled: !!r.notify_enabled,
  snoozeDefault: r.snooze_minutes || 30,
  theme: r.theme || 'light',
  hintDismissed: !!r.hint_dismissed,
  timezone: r.timezone || 'UTC',
});

const DB_TO_APP_PLANT = (r) => ({
  id: r.id,
  name: r.name,
  species: r.species || '',
  category: r.category,
  location: r.location || '',
  plantingDate: r.planting_date || '',
  notes: r.notes || '',
  photoPath: r.photo_path || null,
  photoSeed: r.photo_seed || null,
  createdAt: r.created_at,
});

const DB_TO_APP_SCHEDULE = (r) => ({
  id: r.id,
  plantId: r.plant_id,
  activity: r.activity,
  description: r.description || '',
  notes: r.notes || '',
  startDate: r.start_at,
  nextDueAt: r.next_due_at,
  recurrence: { type: r.recurrence_type, interval: r.recurrence_interval },
  notify: !!r.notify,
  status: r.status,
  createdAt: r.created_at,
});

const DB_TO_APP_OCCURRENCE = (r) => ({
  id: r.id,
  scheduleId: r.schedule_id,
  plantId: r.plant_id,
  activity: r.activity,
  description: r.description || '',
  notes: r.notes || '',
  dueAt: r.due_at,
  status: r.status,
  snoozedUntil: r.snoozed_until || null,
  snoozeCount: r.snooze_count || 0,
  snoozeAlerted: !!r.snooze_alerted,
  notifiedAt: r.notified_at || null,
  completedAt: r.completed_at || null,
});

const DB_TO_APP_HISTORY = (r) => ({
  id: r.id,
  plantId: r.plant_id,
  scheduleId: r.schedule_id || null,
  activity: r.activity,
  scheduledAt: r.scheduled_at,
  completedAt: r.completed_at,
  notes: r.notes || '',
});

const DB_TO_APP_CHAT = (r) => ({
  id: r.id,
  role: r.role,
  text: r.text,
  at: r.created_at,
});

async function refresh(){
  if (!supabase) return null;
  const { data: { user }, error: userError } = await supabase.auth.getUser();
  if (userError || !user) throw new Error('You are not signed in.');

  const [profile, plants, schedules, occurrences, history, chat] = await Promise.all([
    supabase.from('profiles').select('*').eq('id', user.id).single(),
    supabase.from('plants').select('*').order('created_at'),
    supabase.from('schedules').select('*').order('start_at'),
    supabase.from('occurrences').select('*').order('due_at'),
    supabase.from('history').select('*').order('completed_at', { ascending: false }),
    supabase.from('chat_messages').select('*').order('created_at'),
  ]);

  if (profile.error) throw profile.error;
  if (plants.error) throw plants.error;
  if (schedules.error) throw schedules.error;
  if (occurrences.error) throw occurrences.error;
  if (history.error) throw history.error;
  if (chat.error) throw chat.error;

  setDb({
    v: 2,
    profile: DB_TO_APP_PROFILE(profile.data),
    plants: plants.data.map(DB_TO_APP_PLANT),
    schedules: schedules.data.map(DB_TO_APP_SCHEDULE),
    occurrences: occurrences.data.map(DB_TO_APP_OCCURRENCE),
    history: history.data.map(DB_TO_APP_HISTORY),
    chat: chat.data.map(DB_TO_APP_CHAT),
  });
  return db;
}

export async function loadAccount(){
  if (!supabase) return null;
  const { data: { session }, error: sessionError } = await supabase.auth.getSession();
  if (sessionError) throw sessionError;
  if (!session) { setDb(null); return null; }

  const deviceTz = Intl.DateTimeFormat().resolvedOptions().timeZone || 'UTC';
  const { data: profile, error } = await supabase.from('profiles').select('*').eq('id', session.user.id).maybeSingle();
  if (error) throw error;
  if (!profile){
    const { error: insertError } = await supabase.from('profiles').insert({
      id: session.user.id,
      display_name: (session.user.user_metadata && session.user.user_metadata.name) ||
        (session.user.email || 'friend').split('@')[0],
      timezone: deviceTz,
    });
    if (insertError) throw insertError;
  } else if (profile.timezone !== deviceTz){
    await supabase.from('profiles').update({ timezone: deviceTz }).eq('id', session.user.id);
  }

  await refresh();
  await runSync();
  await refresh();
  return db;
}

export async function runSync(){
  if (!supabase || !db) return;
  const { data: { user }, error } = await supabase.auth.getUser();
  if (error || !user) return;
  const { error: syncError } = await supabase.rpc('sync_account', {
    p_now: new Date().toISOString(),
    p_tz: db.profile.timezone || 'UTC',
  });
  if (syncError) throw syncError;
  await refresh();
}

export async function savePlant(p){
  const userId = await currentUserId();
  const mode = p.photoMode || (p.photoPath ? 'upload' : p.photoSeed ? 'photo' : 'art');
  let photoPath = p.photoPath || null;
  let photoSeed = p.photoSeed || null;

  if (mode === 'art'){
    photoPath = null; photoSeed = null;
  } else if (mode === 'photo'){
    photoPath = null; photoSeed = p.photoSeed || null;
  } else if (mode === 'upload'){
    if (p.photoFile){
      const path = `${userId}/${crypto.randomUUID()}.jpg`;
      const { error } = await supabase.storage.from('plant-photos').upload(path, p.photoFile, {
        contentType: 'image/jpeg',
        upsert: false,
      });
      if (error) throw error;
      photoPath = path; photoSeed = null;
    } else if (!p.photoPath){
      photoPath = null; photoSeed = null;
    }
  }

  const row = {
    name: p.name,
    species: p.species || '',
    category: p.category || 'indoor',
    location: p.location || '',
    planting_date: p.plantingDate || null,
    notes: p.notes || '',
    photo_path: photoPath,
    photo_seed: photoSeed,
  };

  if (p.id){
    const { data, error } = await supabase.from('plants').update(row).eq('id', p.id).select().single();
    if (error) throw error;
    const saved = DB_TO_APP_PLANT(data);
    await refresh();
    return saved;
  }

  const { data, error } = await supabase.from('plants').insert({ id: crypto.randomUUID(), user_id: userId, ...row }).select().single();
  if (error) throw error;
  const saved = DB_TO_APP_PLANT(data);
  await refresh();
  return saved;
}

export async function deletePlant(id){
  const { error } = await supabase.from('plants').delete().eq('id', id);
  if (error) throw error;
  await refresh();
}

export async function saveSchedule(s){
  const userId = await currentUserId();
  const row = {
    plant_id: s.plantId,
    activity: s.activity,
    description: s.description || '',
    notes: s.notes || '',
    start_at: s.startDate,
    next_due_at: s.nextDueAt,
    recurrence_type: s.recurrence.type,
    recurrence_interval: Math.max(1, s.recurrence.interval || 1),
    notify: !!s.notify,
    status: s.status || 'active',
  };

  if (s.id){
    const { data, error } = await supabase.from('schedules').update(row).eq('id', s.id).select().single();
    if (error) throw error;
    // Edits restart the pending occurrences; completed history is kept.
    await supabase.from('occurrences').delete().eq('schedule_id', s.id).eq('status', 'pending');
    const updated = DB_TO_APP_SCHEDULE(data);
    await runSync();
    return updated;
  }

  const { data, error } = await supabase.from('schedules').insert({ id: crypto.randomUUID(), user_id: userId, ...row }).select().single();
  if (error) throw error;
  const saved = DB_TO_APP_SCHEDULE(data);
  await runSync();
  return saved;
}

export async function deleteSchedule(id){
  const { error } = await supabase.from('schedules').delete().eq('id', id);
  if (error) throw error;
  await runSync();
}

export async function toggleSchedule(id, status){
  const { error } = await supabase.from('schedules').update({ status, updated_at: new Date().toISOString() }).eq('id', id);
  if (error) throw error;
  await runSync();
}

export async function completeTask(scheduleId, dueAt, note){
  const { error } = await supabase.rpc('complete_task', {
    p_schedule_id: scheduleId,
    p_due_at: dueAt,
    p_note: note || null,
  });
  if (error) throw error;
  await refresh();
}

export async function snoozeTask(scheduleId, dueAt, minutes){
  const { error } = await supabase.rpc('snooze_task', {
    p_schedule_id: scheduleId,
    p_due_at: dueAt,
    p_minutes: minutes,
  });
  if (error) throw error;
  await refresh();
}

export async function rescheduleTask(scheduleId, oldDueAt, newDueAt, shift, nextDueAt){
  const { error } = await supabase.rpc('reschedule_task', {
    p_schedule_id: scheduleId,
    p_old_due_at: oldDueAt,
    p_new_due_at: newDueAt,
    p_shift: !!shift,
    p_next_due_at: shift && nextDueAt ? nextDueAt : null,
  });
  if (error) throw error;
  await refresh();
}

export async function logWatering(plantId, note){
  const userId = await currentUserId();
  const { error } = await supabase.from('history').insert({
    id: crypto.randomUUID(),
    user_id: userId,
    plant_id: plantId,
    schedule_id: null,
    activity: 'water',
    scheduled_at: new Date().toISOString(),
    completed_at: new Date().toISOString(),
    notes: note || 'Watered (logged manually)',
  });
  if (error) throw error;
  await refresh();
}

export async function saveProfile(p){
  const userId = await currentUserId();
  const { error } = await supabase.from('profiles').upsert({
    id: userId,
    display_name: p.name || 'friend',
    snooze_minutes: p.snoozeDefault || 30,
    notify_enabled: !!p.notifyEnabled,
    theme: p.theme || 'light',
    hint_dismissed: !!p.hintDismissed,
    timezone: p.timezone || Intl.DateTimeFormat().resolvedOptions().timeZone || 'UTC',
  }, { onConflict: 'id' });
  if (error) throw error;
  return { ...p, timezone: p.timezone || Intl.DateTimeFormat().resolvedOptions().timeZone || 'UTC' };
}

export async function addChatMessage(role, text){
  const userId = await currentUserId();
  const { data, error } = await supabase.from('chat_messages').insert({ user_id: userId, role, text }).select().single();
  if (error) throw error;
  const message = DB_TO_APP_CHAT(data);
  if (db) db.chat.push(message);
  return message;
}

export async function clearChat(){
  const userId = await currentUserId();
  const { error } = await supabase.from('chat_messages').delete().eq('user_id', userId);
  if (error) throw error;
  if (db) db.chat = [];
}

export async function clearAllData(){
  const userId = await currentUserId();
  const { error: chatError } = await supabase.from('chat_messages').delete().eq('user_id', userId);
  if (chatError) throw chatError;
  const { error: plantError } = await supabase.from('plants').delete().eq('user_id', userId);
  if (plantError) throw plantError;
  await refresh();
}

export async function applySmartWatering(plantId, sw){
  const userId = await currentUserId();
  const existing = db && db.schedules.find(s => s.plantId === plantId && s.activity === 'water' && s.status === 'active');
  const row = {
    plant_id: plantId,
    activity: 'water',
    description: 'Smart watering · tuned to type, season & last watering',
    notes: 'Interval recalculated by the smart watering engine.',
    start_at: sw.nextISO,
    next_due_at: sw.nextISO,
    recurrence_type: 'days',
    recurrence_interval: sw.interval,
    notify: true,
    status: 'active',
  };

  if (existing){
    const { error } = await supabase.from('schedules').update(row).eq('id', existing.id);
    if (error) throw error;
    await supabase.from('occurrences').delete().eq('schedule_id', existing.id).eq('status', 'pending');
  } else {
    const { error } = await supabase.from('schedules').insert({ id: crypto.randomUUID(), user_id: userId, ...row });
    if (error) throw error;
  }
  await runSync();
}
