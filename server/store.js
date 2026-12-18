// All app data lives in one JSON document held in memory and saved after each change.
// That is plenty for a personal blocker with a handful of users and devices.
//
// Where it is saved:
//   DATABASE_URL set  -> one row in a Postgres table (survives redeploys; e.g. Neon's free tier)
//   otherwise         -> DATA_DIR/data.json (default ./data; wiped on Render redeploys
//                        unless DATA_DIR points at a persistent disk)
import fs from "node:fs/promises";
import path from "node:path";

const EMPTY = () => ({ version: 1, users: {}, meta: {} });

class FileBackend {
  constructor(dir) {
    this.file = path.join(dir, "data.json");
    this.dir = dir;
  }
  describe() {
    return `file ${this.file}`;
  }
  async load() {
    try {
      return JSON.parse(await fs.readFile(this.file, "utf8"));
    } catch (e) {
      if (e.code === "ENOENT") return null;
      throw e;
    }
  }
  async save(doc) {
    await fs.mkdir(this.dir, { recursive: true });
    const tmp = `${this.file}.tmp`;
    await fs.writeFile(tmp, JSON.stringify(doc));
    await fs.rename(tmp, this.file); // atomic: never leaves a half-written file
  }
}

class PgBackend {
  constructor(url) {
    this.url = url;
  }
  describe() {
    return "postgres";
  }
  async init() {
    const { default: pg } = await import("pg");
    const local = /@(localhost|127\.0\.0\.1)[:/]/.test(this.url);
    this.pool = new pg.Pool({
      connectionString: this.url,
      ssl: local || /sslmode=disable/.test(this.url) ? false : { rejectUnauthorized: false },
      max: 2,
    });
    await this.pool.query(
      "CREATE TABLE IF NOT EXISTS freedom_state (id int PRIMARY KEY, doc jsonb NOT NULL, updated_at timestamptz NOT NULL DEFAULT now())",
    );
  }
  async load() {
    const r = await this.pool.query("SELECT doc FROM freedom_state WHERE id = 1");
    return r.rows[0]?.doc ?? null;
  }
  async save(doc) {
    await this.pool.query(
      "INSERT INTO freedom_state (id, doc) VALUES (1, $1) ON CONFLICT (id) DO UPDATE SET doc = EXCLUDED.doc, updated_at = now()",
      [JSON.stringify(doc)],
    );
  }
}

export class Store {
  constructor({ databaseUrl, dataDir } = {}) {
    this.backend = databaseUrl ? new PgBackend(databaseUrl) : new FileBackend(dataDir || "./data");
    this.doc = EMPTY();
    this.saving = Promise.resolve();
    this.dirty = false;
  }

  async init() {
    if (this.backend.init) await this.backend.init();
    const loaded = await this.backend.load();
    if (loaded) this.doc = { ...EMPTY(), ...loaded };
    return this;
  }

  get users() {
    return this.doc.users;
  }
  get meta() {
    return this.doc.meta;
  }

  // Saves are queued one after another; a burst of changes collapses into one write.
  save() {
    this.dirty = true;
    this.saving = this.saving.catch(() => {}).then(async () => {
      if (!this.dirty) return;
      this.dirty = false;
      try {
        await this.backend.save(this.doc);
      } catch (e) {
        this.dirty = true;
        console.error("saving data failed:", e.message);
        throw e;
      }
    });
    return this.saving;
  }
}
