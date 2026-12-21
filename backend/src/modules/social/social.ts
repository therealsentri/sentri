import type pg from 'pg';

export interface Presence {
  userId: string;
  lat: number;
  lon: number;
  at: number;
  message: string;
}

export interface Progress {
  userId: string;
  weekKm: number;
  monthKm: number;
  yearKm: number;
  steps: number;
  badges: string[];
  at: number;
}

export interface SocialStore {
  putPresence(p: Presence): Promise<void>;
  presenceFor(ids: string[]): Promise<Presence[]>;
  putProgress(p: Progress): Promise<void>;
  progressFor(ids: string[]): Promise<Progress[]>;
}

export class PgSocial implements SocialStore {
  constructor(private readonly pool: pg.Pool) {}
  async putPresence(p: Presence) {
    await this.pool.query(
      `INSERT INTO user_presence(user_id,lat,lon,seen_at,message) VALUES($1,$2,$3,$4,$5)
       ON CONFLICT(user_id) DO UPDATE SET lat=EXCLUDED.lat, lon=EXCLUDED.lon,
       seen_at=EXCLUDED.seen_at, message=EXCLUDED.message`,
      [p.userId, p.lat, p.lon, p.at, p.message.slice(0, 160)],
    );
  }
  async presenceFor(ids: string[]) {
    if (!ids.length) return [];
    const r = await this.pool.query(
      'SELECT user_id,lat,lon,seen_at,message FROM user_presence WHERE user_id = ANY($1::text[])',
      [ids],
    );
    return r.rows.map((x) => ({
      userId: String(x.user_id), lat: Number(x.lat), lon: Number(x.lon),
      at: Number(x.seen_at), message: String(x.message ?? ''),
    }));
  }
  async putProgress(p: Progress) {
    await this.pool.query(
      `INSERT INTO user_progress(user_id,week_km,month_km,year_km,steps,badges,updated_at)
       VALUES($1,$2,$3,$4,$5,$6,$7)
       ON CONFLICT(user_id) DO UPDATE SET week_km=EXCLUDED.week_km, month_km=EXCLUDED.month_km,
       year_km=EXCLUDED.year_km, steps=EXCLUDED.steps, badges=EXCLUDED.badges, updated_at=EXCLUDED.updated_at`,
      [p.userId, p.weekKm, p.monthKm, p.yearKm, p.steps, JSON.stringify(p.badges.slice(0, 40)), p.at],
    );
  }
  async progressFor(ids: string[]) {
    if (!ids.length) return [];
    const r = await this.pool.query(
      'SELECT user_id,week_km,month_km,year_km,steps,badges,updated_at FROM user_progress WHERE user_id = ANY($1::text[])',
      [ids],
    );
    return r.rows.map((x) => {
      let badges: string[] = [];
      try { const j = JSON.parse(String(x.badges ?? '[]')); if (Array.isArray(j)) badges = j.filter((v) => typeof v === 'string').slice(0, 40); } catch { /* ignore */ }
      return {
        userId: String(x.user_id), weekKm: Number(x.week_km), monthKm: Number(x.month_km),
        yearKm: Number(x.year_km), steps: Number(x.steps), badges, at: Number(x.updated_at),
      };
    });
  }
}

export class MemorySocial implements SocialStore {
  private readonly presence = new Map<string, Presence>();
  private readonly progress = new Map<string, Progress>();
  async putPresence(p: Presence) { this.presence.set(p.userId, { ...p }); }
  async presenceFor(ids: string[]) { return ids.map((id) => this.presence.get(id)).filter((p): p is Presence => !!p).map((p) => ({ ...p })); }
  async putProgress(p: Progress) { this.progress.set(p.userId, { ...p }); }
  async progressFor(ids: string[]) { return ids.map((id) => this.progress.get(id)).filter((p): p is Progress => !!p).map((p) => ({ ...p, badges: [...p.badges] })); }
}
