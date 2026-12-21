import "jsr:@supabase/functions-js@2.4.5/edge-runtime.d.ts";
import postgres from "npm:postgres@3.4.7";

const CANONICAL_SUPABASE_URL = "https://xyefkykwuppbweabvvmk.supabase.co";
const EMBEDDING_DIMENSIONS = 384;

if (Deno.env.get("SUPABASE_URL") !== CANONICAL_SUPABASE_URL) {
  throw new Error("MEMORY_EMBEDDER_TARGET_DENIED");
}
const dbUrl = Deno.env.get("SUPABASE_DB_URL");
if (!dbUrl) {
  throw new Error("MEMORY_EMBEDDER_DB_UNAVAILABLE");
}

const sql = postgres(dbUrl, {
  prepare: false,
  max: 2,
  connect_timeout: 5,
  idle_timeout: 10,
});

type BuiltinAiSession = {
  run: (
    input: string,
    opts: { mean_pool: boolean; normalize: boolean },
  ) => Promise<unknown>;
};
let cachedModel: BuiltinAiSession | null = null;

async function embedText(text: string): Promise<number[]> {
  const supabaseGlobal = (
    globalThis as unknown as {
      Supabase?: { ai?: { Session?: new (model: string) => BuiltinAiSession } };
    }
  ).Supabase;
  const SessionCtor = supabaseGlobal?.ai?.Session;
  if (typeof SessionCtor !== "function") {
    throw new Error("SUPABASE_AI_SESSION_UNAVAILABLE");
  }
  if (!cachedModel) {
    cachedModel = new SessionCtor("gte-small");
  }
  const output = await cachedModel.run(text, {
    mean_pool: true,
    normalize: true,
  });
  const vector = Array.isArray(output)
    ? output
    : ArrayBuffer.isView(output)
    ? Array.from(output as Float32Array)
    : null;
  if (
    !vector ||
    vector.length !== EMBEDDING_DIMENSIONS ||
    vector.some((n) => typeof n !== "number" || !Number.isFinite(n))
  ) {
    throw new Error("INVALID_EMBEDDING_OUTPUT");
  }
  return vector as number[];
}

async function sha256Hex(value: string): Promise<string> {
  const digest = await crypto.subtle.digest(
    "SHA-256",
    new TextEncoder().encode(value),
  );
  return Array.from(new Uint8Array(digest))
    .map((b) => b.toString(16).padStart(2, "0"))
    .join("");
}

function respond(body: unknown, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: {
      "content-type": "application/json; charset=utf-8",
      "cache-control": "no-store",
    },
  });
}

Deno.serve(async (request: Request) => {
  if (request.method !== "POST") {
    return respond({ ok: false, error: "method_not_allowed" }, 405);
  }
  const token = request.headers.get("x-embedder-token")?.trim() ?? "";
  if (!token || token.length < 32 || token.length > 256) {
    return respond({ ok: false, error: "unauthorized" }, 401);
  }

  let body: { job_id?: unknown; batch_size?: unknown };
  try {
    body = await request.json();
  } catch {
    return respond({ ok: false, error: "invalid_json" }, 400);
  }
  const jobId = typeof body.job_id === "string" ? body.job_id.trim() : "";
  if (!/^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(jobId)) {
    return respond({ ok: false, error: "invalid_job_id" }, 400);
  }

  const tokenHash = await sha256Hex(token);
  const claimed = await sql`
    UPDATE pandora_memory_native.always_on_embedder_jobs
    SET status = 'running'
    WHERE id = ${jobId}::uuid
      AND token_hash = ${tokenHash}
      AND status = 'dispatched'
      AND expires_at > now()
    RETURNING id, batch_size
  `;
  if (!claimed.length) {
    return respond({ ok: false, error: "forbidden" }, 403);
  }

  const rawBatch = typeof body.batch_size === "number" ? body.batch_size : claimed[0].batch_size;
  const batchSize = Math.min(Math.max(Number(rawBatch) || 1, 1), 1);

  try {
    const rows = await sql`
      SELECT
        m.id,
        m.project_id,
        m.namespace::text AS namespace,
        m.title,
        m.body,
        m.source_summary,
        COALESCE(
          m.content_hash,
          encode(
            extensions.digest(
              convert_to(COALESCE(m.title, '') || E'\n' || COALESCE(m.body, ''), 'UTF8'),
              'sha256'
            ),
            'hex'
          )
        ) AS effective_hash
      FROM pandora_memory_native.memory_items m
      LEFT JOIN pandora_memory_native.memory_item_embeddings e
        ON e.memory_item_id = m.id
      WHERE m.is_active = true
        AND m.revoked_at IS NULL
        AND m.superseded_by IS NULL
        AND m.canon_status IN ('hard_canon', 'soft_canon')
        AND (
          e.memory_item_id IS NULL
          OR e.content_hash IS DISTINCT FROM COALESCE(
            m.content_hash,
            encode(
              extensions.digest(
                convert_to(COALESCE(m.title, '') || E'\n' || COALESCE(m.body, ''), 'UTF8'),
                'sha256'
              ),
              'hex'
            )
          )
        )
      ORDER BY m.updated_at DESC, m.id ASC
      LIMIT ${batchSize}
    `;

    let embedded = 0;
    for (const row of rows) {
      const text = [row.title, row.source_summary, row.body]
        .filter((part): part is string => typeof part === "string" && part.trim().length > 0)
        .join("\n")
        .slice(0, 1800);
      if (!text) continue;
      const vector = await embedText(text);
      const vecLiteral = `[${vector.join(",")}]`;
      await sql`
        INSERT INTO pandora_memory_native.memory_item_embeddings (
          memory_item_id, project_id, namespace, model_id, dimensions, content_hash, embedding, embedded_at
        ) VALUES (
          ${row.id}::uuid,
          ${row.project_id}::uuid,
          ${row.namespace},
          'Supabase/gte-small',
          384,
          ${row.effective_hash},
          ${vecLiteral}::extensions.vector(384),
          now()
        )
        ON CONFLICT (memory_item_id) DO UPDATE SET
          project_id = EXCLUDED.project_id,
          namespace = EXCLUDED.namespace,
          model_id = EXCLUDED.model_id,
          dimensions = EXCLUDED.dimensions,
          content_hash = EXCLUDED.content_hash,
          embedding = EXCLUDED.embedding,
          embedded_at = now()
      `;
      embedded += 1;
    }

    const [{ remaining }] = await sql`
      SELECT count(*)::int AS remaining
      FROM pandora_memory_native.memory_items m
      LEFT JOIN pandora_memory_native.memory_item_embeddings e
        ON e.memory_item_id = m.id
      WHERE m.is_active = true
        AND m.revoked_at IS NULL
        AND m.superseded_by IS NULL
        AND m.canon_status IN ('hard_canon', 'soft_canon')
        AND (
          e.memory_item_id IS NULL
          OR e.content_hash IS DISTINCT FROM COALESCE(
            m.content_hash,
            encode(
              extensions.digest(
                convert_to(COALESCE(m.title, '') || E'\n' || COALESCE(m.body, ''), 'UTF8'),
                'sha256'
              ),
              'hex'
            )
          )
        )
    `;

    await sql`
      UPDATE pandora_memory_native.always_on_embedder_jobs
      SET status = 'completed',
          embedded_count = ${embedded},
          remaining_count = ${remaining},
          completed_at = now()
      WHERE id = ${jobId}::uuid
    `;

    return respond({ ok: true, embedded, remaining });
  } catch (error) {
    const message = error instanceof Error ? error.message : String(error);
    await sql`
      UPDATE pandora_memory_native.always_on_embedder_jobs
      SET status = 'failed',
          last_error = ${message.slice(0, 500)},
          completed_at = now()
      WHERE id = ${jobId}::uuid
    `;
    return respond({ ok: false, error: "embedder_failed" }, 500);
  }
});
