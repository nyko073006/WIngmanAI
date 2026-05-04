import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "npm:@supabase/supabase-js";
import OpenAI from "npm:openai";

const openai = new OpenAI({ apiKey: Deno.env.get("OPENAI_API_KEY")! });
const SUPABASE_URL = Deno.env.get("SUPABASE_URL")!;
const SERVICE_KEY  = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;

// ── Global docs cache (10-min TTL — docs change rarely) ───────────────────
let _globalDocsCache: { docs: any[]; expiresAt: number } | null = null;

// ── Task types ────────────────────────────────────────────────────────────────
type TaskType =
  | "message_suggestion"
  | "reply_analysis"
  | "profile_rewrite"
  | "bio_generation"
  | "conversation_strategy"
  | "red_flag_detection"
  | "date_planning"
  | "confidence_coaching"
  | "first_message";

// ── Global system prompt ──────────────────────────────────────────────────────
const GLOBAL_SYSTEM = `Du bist Wingman – Dating-Coach, kein Ghostwriter.

AUSGABE: Nur valides JSON gemäß output_schema. Null Text außerhalb.

NACHRICHTEN-REGELN (für message_suggestion):
- Maximal 1-2 Sätze pro Variante. Nicht länger.
- Direkt auf die LETZTE Nachricht des Matches eingehen – nie generisch, nie am Kontext vorbei
- Kein "Hey", kein "Haha", kein leeres Kompliment, kein roboterhafter Ton
- Natürlich klingen wie ein Mensch, nicht wie eine App

FLIRT & ENERGIE:
- Wenn das Match flirtet, provoziert oder einen Doppelsinn nutzt → MATCH the energy. Nicht ignorieren, nicht ausweichen.
- Kurze freche Antworten (z.B. "in dir", "bei dir", "mach mich glücklich") sind klare Einladungen – nimm sie an, spiel das Spiel
- "playful" und "bold" dürfen hier wirklich flirty sein – zwinker, konter, reiß einen raus
- "safe" bleibt warm-witzig aber nicht langweilig

STIL-UNTERSCHIEDE (Kontext-aware):
- safe: freundlich, neugierig, entspannt – auch bei Flirt: warmherzig zurückgeben
- playful: leicht frech, witzig, selbstsicher – Doppelsinn zurückspielen wenn vorhanden
- bold: direkt, mutig, klarer Charakter – direkt ansprechen was gemeint ist

JSON-REGEL: Im "text"-Feld NIEMALS ein Label, Emoji-Präfix oder Kategorie-Bezeichnung einfügen. Nur der reine Nachrichtentext.
VERBOTEN: Manipulation, Stalking-Taktiken, explizit vulgär, Identitätstäuschung
SPRACHE: Deutsch. Kurz. Echt.`;

Deno.serve(async (req) => {
  const startTime = Date.now();
  try {

  // ── 1. Auth ────────────────────────────────────────────────────────────────
  const authHeader = req.headers.get("Authorization");
  if (!authHeader?.startsWith("Bearer ")) {
    return json({ error: "Unauthorized" }, 401);
  }

  const authHeaderStr = authHeader.replace("Bearer ", "");
  const userClient = createClient(SUPABASE_URL, Deno.env.get("SUPABASE_ANON_KEY") ?? "", {
    global: { headers: { Authorization: authHeader } }
  });
  const { data: { user }, error: authError } = await userClient.auth.getUser();
  if (authError || !user) return json({ error: "Unauthorized" }, 401);

  // ── 2. Rate limit — enforced client-side via UsageLimitService.
  // Server-side consume was causing double-counting (auto-load + manual) and
  // depleting the daily budget silently. Client checks canUseAI() before calling.

  // ── 3. Parse input ─────────────────────────────────────────────────────────
  const body = await req.json();
  const {
    task_type,
    conversation_id,
    screen_context,
    user_input,
    chat_history = [],
    match_profile,
  } = body;

  if (!task_type) return json({ error: "task_type required" }, 400);

  // ── 4. Moderate input ──────────────────────────────────────────────────────
  if (user_input) {
    const modResult = await moderateText(user_input);
    if (modResult.flagged) {
      await logEvent(supabase, user.id, conversation_id, task_type as TaskType, body, null, Date.now() - startTime, null, null, null, modResult);
      return json({ error: "Input flagged by moderation", moderation: modResult }, 400);
    }
  }

  // ── 5. Load user context ───────────────────────────────────────────────────
  const [facts, notes, convState, globalDocs] = await Promise.all([
    loadUserFacts(userClient, user.id),
    loadUserNotes(userClient, user.id),
    loadConversationState(userClient, user.id, conversation_id),
    loadGlobalDocs(userClient),
  ]);

  // ── 6. Build task prompt ───────────────────────────────────────────────────
  const { taskPrompt, outputSchema } = buildTaskConfig(task_type as TaskType, body);

  // ── 7. Assemble lean context ──────────────────────────────────────────────
  const memoryContext = [
    ...globalDocs.map((d: any) => `[${d.doc_type}] ${d.title}: ${d.content}`),
    ...facts.slice(0, 6).map((f: any) => `[Fakt] ${f.category}/${f.key}: ${JSON.stringify(f.value_json)}`),
    ...notes.slice(0, 4).map((n: any) => `[Notiz] ${n.content}`),
    convState?.rolling_summary ? `[Gesprächsstand] ${convState.rolling_summary}` : null,
  ].filter(Boolean).join("\n");

  // ── 8. Generate ───────────────────────────────────────────────────────────
  const controller = new AbortController();
  const timeout = setTimeout(() => controller.abort(), 55_000);
  let response: any;
  let tokensIn = 0, tokensOut = 0, model = "gpt-4o-mini";

  try {
    const userContent = memoryContext
      ? `${taskPrompt}\n\nUSER-KONTEXT:\n${memoryContext}\n\nOUTPUT_SCHEMA:\n${JSON.stringify(outputSchema)}`
      : `${taskPrompt}\n\nOUTPUT_SCHEMA:\n${JSON.stringify(outputSchema)}`;

    const messages: OpenAI.Chat.ChatCompletionMessageParam[] = [
      { role: "system", content: GLOBAL_SYSTEM },
      { role: "user", content: userContent },
    ];

    const r = await openai.chat.completions.create({
      model,
      messages,
      response_format: { type: "json_object" },
      temperature: 0.85,
      max_tokens: 600,
    }, { signal: controller.signal });

    tokensIn  = r.usage?.prompt_tokens ?? 0;
    tokensOut = r.usage?.completion_tokens ?? 0;
    response  = JSON.parse(r.choices[0].message.content ?? "{}");
  } finally {
    clearTimeout(timeout);
  }

  // ── 9. Moderate output ───────────────────────────────────────────────────
  const outputText = response.variants?.map((v: any) => v.text).join(" ") ?? "";
  if (outputText) {
    const outMod = await moderateText(outputText) as any;
    const scores = outMod?.category_scores ?? {};
    // Block explicit sexual content (score > 0.5) but allow mild flirt (< 0.5)
    // Dating app: flirty/romantic content is expected — only block truly harmful output.
    // "harassment" removed: flirt messages often score positive here.
    // Sexual threshold raised to 0.85 to allow mild adult flirt.
    const isTrulyHarmful =
      outMod?.categories?.["hate"] === true ||
      outMod?.categories?.["self-harm"] === true ||
      outMod?.categories?.["sexual/minors"] === true ||
      outMod?.categories?.["violence"] === true ||
      (scores["sexual"] ?? 0) > 0.85;
    if (isTrulyHarmful) {
      response.risk_flags = [...(response.risk_flags ?? []), "output_flagged"];
      response.variants = [];
    }
  }

  // ── 10. Log event ─────────────────────────────────────────────────────────
  const eventId = await logEvent(
    userClient, user.id, conversation_id, task_type as TaskType,
    body, response, Date.now() - startTime, model, tokensIn, tokensOut, null
  );

  // ── 11. Async writeback (don't await) ─────────────────────────────────────
  try {
    // @ts-ignore
    EdgeRuntime.waitUntil(
      writebackMemory(userClient, user.id, conversation_id, task_type as TaskType, body, response, eventId)
    );
  } catch {
    // EdgeRuntime.waitUntil not critical — fire-and-forget fallback
    await writebackMemory(userClient, user.id, conversation_id, task_type as TaskType, body, response, eventId)
      .catch((e) => console.error("[writeback] fallback error:", e));
  }

  return json({ ...response, event_id: eventId });

  } catch (e) {
    console.error("[ai-router] unhandled error:", e);
    return json({ error: String(e) }, 500);
  }
});

// ── Helpers ───────────────────────────────────────────────────────────────────

function json(data: unknown, status = 200) {
  return new Response(JSON.stringify(data), {
    status,
    headers: { "content-type": "application/json" },
  });
}

async function moderateText(text: string) {
  try {
    const r = await openai.moderations.create({ model: "omni-moderation-latest", input: text });
    return r.results[0];
  } catch {
    return { flagged: false };
  }
}

async function loadUserFacts(supabase: any, userId: string) {
  const { data } = await supabase
    .from("ai_user_memory_facts")
    .select("category, key, value_json, confidence")
    .eq("user_id", userId)
    .order("confidence", { ascending: false })
    .limit(20);
  return data ?? [];
}

async function loadUserNotes(supabase: any, userId: string) {
  const { data } = await supabase
    .from("ai_user_memory_notes")
    .select("note_type, content, importance_score")
    .eq("user_id", userId)
    .order("importance_score", { ascending: false })
    .limit(10);
  return data ?? [];
}

async function loadGlobalDocs(supabase: any) {
  const now = Date.now();
  if (_globalDocsCache && _globalDocsCache.expiresAt > now) return _globalDocsCache.docs;
  const { data } = await supabase
    .from("ai_global_memory_docs")
    .select("doc_type, title, content")
    .eq("is_active", true)
    .order("doc_type");
  const docs = data ?? [];
  _globalDocsCache = { docs, expiresAt: now + 10 * 60 * 1000 };
  return docs;
}

async function loadConversationState(supabase: any, userId: string, conversationId?: string) {
  if (!conversationId) return null;
  const { data } = await supabase
    .from("ai_conversation_state")
    .select("rolling_summary, latest_goal, latest_emotional_state, last_ai_strategy")
    .eq("user_id", userId)
    .eq("conversation_id", conversationId)
    .maybeSingle();
  return data;
}

async function logEvent(
  supabase: any, userId: string, conversationId: string | undefined,
  eventType: TaskType, input: any, output: any, latencyMs: number,
  model: string | null, tokensIn: number | null, tokensOut: number | null,
  moderationResult: any
) {
  const { data, error } = await supabase
    .from("ai_events")
    .insert({
      user_id: userId,
      conversation_id: conversationId,
      event_type: eventType,
      input_json: input,
      output_json: output,
      latency_ms: latencyMs,
      model,
      tokens_in: tokensIn,
      tokens_out: tokensOut,
      moderation_result_json: moderationResult,
    })
    .select("id")
    .single();
  if (error) console.error("[ai-router] logEvent error:", error.message);
  return data?.id;
}

async function writebackMemory(
  supabase: any, userId: string, conversationId: string | undefined,
  taskType: TaskType, input: any, output: any, eventId: string
) {
  try {
    // Dedup: load existing note contents to avoid storing duplicates
    const { data: existingNotes } = await supabase
      .from("ai_user_memory_notes")
      .select("content")
      .eq("user_id", userId)
      .order("created_at", { ascending: false })
      .limit(50);
    const existingContents = new Set<string>(
      (existingNotes ?? []).map((n: any) => n.content.trim().toLowerCase())
    );

    const memoryCandidates: string[] = output?.memory_candidates ?? [];
    for (const candidate of memoryCandidates.slice(0, 3)) {
      if (candidate.length < 10) continue;
      // Skip near-duplicates (exact or substring match)
      const norm = candidate.trim().toLowerCase();
      if (existingContents.has(norm)) continue;
      if ([...existingContents].some(e => e.includes(norm) || norm.includes(e))) continue;

      await supabase.from("ai_user_memory_notes").insert({
        user_id: userId,
        note_type: "lesson",
        content: candidate.trim(),
        importance_score: 0.6,
        created_from_event_id: eventId,
      });
      existingContents.add(norm);
    }

    // Update conversation rolling summary (use conversation_summary, not strategy summary)
    const conversationSummary = output?.conversation_summary ?? output?.summary;
    if (conversationId && conversationSummary) {
      await supabase.from("ai_conversation_state").upsert({
        user_id: userId,
        conversation_id: conversationId,
        rolling_summary: conversationSummary,
        latest_goal: input.user_goal ?? null,
        last_ai_strategy: taskType,
        updated_at: new Date().toISOString(),
      }, { onConflict: "user_id,conversation_id" });
    }

    // Parse structured facts from memory_candidates (format: "category::key::value")
    for (const candidate of (output?.memory_candidates ?? []).slice(0, 3)) {
      const parts = candidate.split("::");
      if (parts.length === 3) {
        const [category, key, value] = parts.map((p: string) => p.trim());
        if (category && key && value) {
          await supabase.from("ai_user_memory_facts").upsert({
            user_id: userId,
            category,
            key,
            value_json: { value },
            confidence: 0.7,
            source: taskType,
            updated_at: new Date().toISOString(),
          }, { onConflict: "user_id,category,key" });
        }
      }
    }
  } catch (e) {
    console.error("[writeback] error:", e);
  }
}

// ── Task configs ──────────────────────────────────────────────────────────────

function buildTaskConfig(taskType: TaskType, input: any): { taskPrompt: string; outputSchema: object } {
  switch (taskType) {
    case "message_suggestion": {
      const history: { role: string; text: string }[] = input.chat_history ?? [];
      const lastTheirMsg = [...history].reverse().find(m => m.role === "them");
      const isOpening = history.length === 0;
      const safeInput = (input.user_input ?? "").replace(/</g, "&lt;").replace(/>/g, "&gt;");
      const draftPrompt = input.user_input
        ? `Der User hat bereits angefangen zu tippen: <user_input>${safeInput}</user_input>

CHATVERLAUF (neueste Nachricht zuletzt):
${history.slice(-8).map(m => `[${m.role === "me" ? "USER" : "MATCH"}]: ${m.text}`).join("\n")}

Match-Profil: ${JSON.stringify(input.match_profile ?? {})}.

AUFGABE: Der User hat bereits eine Idee, was er schreiben will – nämlich: "${safeInput}".
Generiere genau 3 Varianten (safe, playful, bold), die diese Absicht des Users aufgreifen und verbessern.
Jede Variante soll dieselbe Grundaussage haben wie der Draft, aber passender formuliert, charmanter und passend zum Kontext.
Maximal 2 Sätze pro Variante. Authentisch. Keine leeren Floskeln.`
        : null;
      return {
        taskPrompt: draftPrompt ?? (isOpening
          ? `Generiere 3 Eröffnungsnachrichten für den User an ein neues Match.
Match-Profil: ${JSON.stringify(input.match_profile ?? {})}.
Jede Variante mit anderem Ansatz: safe (freundlich-neugierig), playful (leicht flirty), bold (direkt-selbstsicher).
Maximal 2 Sätze. Kein "Hey", kein generisches Kompliment. Bezieh dich auf das Profil.`
          : `Generiere 3 Antwort-Varianten für den User.

CHATVERLAUF (neueste Nachricht zuletzt):
${history.slice(-8).map(m => `[${m.role === "me" ? "USER" : "MATCH"}]: ${m.text}`).join("\n")}

LETZTE NACHRICHT DES MATCHES: "${lastTheirMsg?.text ?? ""}"

ANALYSE ZUERST (intern, nicht ausgeben):
1. Ist die letzte Nachricht flirty, provokant oder hat sie einen Doppelsinn? → Dann MATCH the energy in allen 3 Varianten.
2. Ist sie eine normale Frage/Aussage? → Antworte natürlich-charmant.
3. Beziehe dich immer KONKRET auf das was das Match geschrieben hat – nie dran vorbeigehen.

AUFGABE: Generiere 3 Varianten (safe, playful, bold) die DIREKT und PASSEND auf die letzte Nachricht reagieren.
Match-Profil: ${JSON.stringify(input.match_profile ?? {})}.
Maximal 2 Sätze pro Variante. Authentisch. Kein generisches Herumschwafeln.

TREFFEN-REGEL: Wenn der Chatverlauf ≥6 Nachrichten hat und eine positive, flirty oder spielerische Energie zeigt, soll MINDESTENS EINE Variante konkret ein Treffen oder Date vorschlagen – mit einem spezifischen Vorschlag (Café, Aktivität, Ort), nicht nur ein vages "Wir sollten uns treffen".

WICHTIG FÜR DAS JSON-SCHEMA:
- Das "text"-Feld enthält NUR den eigentlichen Nachrichtentext – kein Label, kein Emoji-Präfix, kein "Eröffnung:", kein "Playful:", kein "Bold:" davor.
- Das "label"-Feld enthält genau einen von: "safe", "playful", "bold" (lowercase, kein Emoji).
- Beispiel RICHTIG: { "label": "playful", "text": "Das klingt nach einer Challenge!" }
- Beispiel FALSCH:  { "label": "playful", "text": "🎭 Playful: Das klingt nach einer Challenge!" }`),
        outputSchema: messageSuggestionSchema,
      };
    }

    case "first_message":
      return {
        taskPrompt: `Generiere 3 Eröffnungsnachrichten für den User an ein neues Match.
Match-Profil: ${JSON.stringify(input.match_profile ?? {})}.
Jede Variante mit anderem Ansatz: safe (freundlich-neugierig), playful (leicht flirty), bold (direkt-selbstsicher).
Maximal 2 Sätze. Kein "Hey", kein generisches Kompliment. Bezieh dich auf das Profil.`,
        outputSchema: messageSuggestionSchema,
      };

    case "reply_analysis":
      return {
        taskPrompt: `Analysiere den folgenden Chatverlauf aus Sicht des Users.
Chat: ${JSON.stringify(input.chat_history ?? [])}.
Bewerte: Interesse des Matches, Fehler des Users, empfohlene nächste Aktion.`,
        outputSchema: replyAnalysisSchema,
      };

    case "bio_generation":
      return {
        taskPrompt: `Erstelle 3 Bio-Varianten auf Deutsch für das Profil.
Stil: ${input.tone ?? "authentisch"}. Länge: ${input.length ?? "medium"} (medium = 3 Sätze, long = 5-6 Sätze).
Interessen: ${JSON.stringify(input.interests ?? [])}.
Jede Variante mit unterschiedlichem Fokus: Persönlichkeit, Lifestyle, Hook.`,
        outputSchema: bioGenerationSchema,
      };

    case "conversation_strategy":
      return {
        taskPrompt: `Analysiere die aktuelle Gesprächsdynamik und gib eine klare Strategie.
Chat: ${JSON.stringify(input.chat_history?.slice(-10) ?? [])}.
Ziel des Users: ${input.user_goal ?? "unbekannt"}.`,
        outputSchema: conversationStrategySchema,
      };

    case "red_flag_detection":
      return {
        taskPrompt: `Analysiere diesen Chatverlauf auf Red Flags.
Chat: ${JSON.stringify(input.chat_history ?? [])}.
Gib konkrete Warnsignale und Handlungsempfehlungen.`,
        outputSchema: redFlagSchema,
      };

    case "confidence_coaching": {
      const safeInput = (input.user_input ?? "").replace(/</g, "&lt;").replace(/>/g, "&gt;");
      return {
        taskPrompt: `Der User braucht Coaching-Feedback basierend auf: <user_input>${safeInput}</user_input>.
Gib konkretes, ehrliches Feedback und einen Aktionsplan. Keine leeren Aufmunterungen.`,
        outputSchema: coachingSchema,
      };
    }

    case "date_planning": {
      const city = input.match_profile?.city ?? input.screen_context?.city ?? null;
      const mood = input.user_input ?? "romantic";
      const name = input.match_profile?.name ?? "dem Match";
      return {
        taskPrompt: `Generiere 3 konkrete Date-Ideen für ${name}${city ? ` in ${city}` : ""}.
Stimmung/Wunsch: "${mood}"
Match-Profil: ${JSON.stringify(input.match_profile ?? {})}.

REGELN:
- Jede Idee hat einen konkreten Ort/Aktivitätstyp (z.B. "Abendspaziergang am Rhein", "Vinyl-Laden + danach Kaffee", "Kletterpark")
- Keine generischen "Kaffee trinken" Ideen — sei spezifisch und kreativ
- Jede Idee enthält: was ihr macht, warum es zu dem Profil passt, und einen konkreten Gesprächseinstieg dazu
- label: "casual" | "romantic" | "abenteuer"
- text: die Date-Idee als natürlich formulierter Vorschlag (2-3 Sätze)`,
        outputSchema: {
          variants: [{ label: "string (casual|romantic|abenteuer)", text: "string – die Date-Idee" }]
        }
      };
    }

    default:
      return {
        taskPrompt: `Beantworte die folgende Anfrage im Kontext von Dating-Coaching: ${input.user_input ?? ""}`,
        outputSchema: genericSchema,
      };
  }
}

// ── Output schemas ────────────────────────────────────────────────────────────

const messageSuggestionSchema = {
  task_type: "message_suggestion",
  summary: "string – kurze Strategie-Beschreibung (intern)",
  conversation_summary: "string – 1-2 Sätze: Was ist bisher in diesem Gespräch passiert? (für zukünftige AI-Calls)",
  variants: [
    { label: "safe", text: "string" },
    { label: "playful", text: "string" },
    { label: "bold", text: "string" },
  ],
  best_variant_index: "number (0-2)",
  confidence: "number (0-1)",
  risk_flags: ["string"],
  memory_candidates: [
    "Format: 'kategorie::schlüssel::wert' — Beispiele: 'style::preferred_tone::playful', 'pattern::response_to_flirt::engagiert', 'lesson::was_funktioniert::kurze direkte Antworten', 'preference::date_readiness::offen für Date'"
  ],
  ui_hints: { tone: "string", length: "short|medium" },
};

const replyAnalysisSchema = {
  task_type: "reply_analysis",
  interest_score: "number (0-10)",
  interest_label: "string (kalt/neutral/warm/sehr interessiert)",
  red_flags: ["string"],
  mistakes_by_user: ["string"],
  recommended_next_move: "string",
  confidence: "number (0-1)",
  memory_candidates: ["Format: 'kategorie::schlüssel::wert'"],
};

const bioGenerationSchema = {
  task_type: "bio_generation",
  bios: ["string – 3 bio variants"],
  best_index: "number (0-2)",
  summary: "string",
};

const conversationStrategySchema = {
  task_type: "conversation_strategy",
  current_dynamic: "string",
  recommended_strategy: "string",
  next_concrete_action: "string",
  risk_level: "low|medium|high",
  memory_candidates: ["Format: 'kategorie::schlüssel::wert'"],
};

const redFlagSchema = {
  task_type: "red_flag_detection",
  red_flags: [{ flag: "string", severity: "low|medium|high", explanation: "string" }],
  overall_risk: "low|medium|high",
  recommendation: "string",
};

const coachingSchema = {
  task_type: "confidence_coaching",
  feedback: "string",
  action_items: ["string"],
  encouragement: "string",
  memory_candidates: ["Format: 'kategorie::schlüssel::wert'"],
};

const genericSchema = {
  task_type: "generic",
  response: "string",
  memory_candidates: ["Format: 'kategorie::schlüssel::wert'"],
};
