// Model audit (task 74): each of the hunter's logged non-crit hits rebuilt in the engine and set
// beside the log.
//
// A hit is replayed with the addon's sheet in force: its level, talents, ranged weapon and ranged
// and melee attack power (taken from the sheet as is, since most Forever gear is server-only and
// missing from the client's item tables). The arrows' DPS is read off the sheet's damage range. The
// log's advanced block gives the target's level and armor, and its unmitigated amount is the damage
// before armor, so the damage formulas and the armor formula are checked apart. Only hits whose
// auras match the sheet's are used (a buff gained in combat is not on the sheet), Hunter's Mark from
// any hunter is applied, and weapon rolls are taken at their middle, so a ratio means something only
// over many hits.
//
// Creature types are not in the log. Targets are sorted by their Arcane Shot hits (no weapon roll):
// near the engine's number they are "plain" (nothing applies to them); about 5% over, they are beasts
// (Troll Beast Slaying). Before Improved Tracking was learned only beasts stand out, so that span
// gives the cleanest check.
import type { Database } from "bun:sqlite";
import { type GameData, type Sheet, type Spell, sheetsAt } from "@trueshot/data";
import { Aura, buildCharacter, type Character, Fight, Rotation, SimConfig, type SimConfigInput, resolveEffects } from "@trueshot/engine";

const SLOTS: Record<number, string> = {
  1: "head", 2: "neck", 3: "shoulder", 5: "chest", 6: "waist", 7: "legs", 8: "feet", 9: "wrist", 10: "hands",
  11: "finger1", 12: "finger2", 13: "trinket1", 14: "trinket2", 15: "back", 16: "mainHand", 17: "offHand", 18: "ranged",
};

// Auras that change no number a sheet shows (tracking, rest, camp, mounts, drink, haste procs): left
// out when matching a hit's auras to the sheet, and applied at the hit.
const NO_STATS = new Set([
  1494, 19883, 19884, 19885, 19880, 19882, 19879, 19878, 2383, 2580, // tracking
  429959, 1229741, 1229739, 1261483, 1283391, 1249519, // rest, camp, Forever extras
  10796, 1133, 6150, 3045, 26635, 20554, 5118, 13159, 1262309, 1328375, 8515, 1292142,
]);
// Buffs a sheet lists that the combat log never shows, so a hit's auras cannot include them: they
// are left out when matching, and the sheet in force says whether they were on. Authority (+28
// attack power) is already in the sheet's attack power; Stolen Power is +16 spell damage.
const LOG_HIDDEN = new Set([1287704, 1318002]);
const HUNTERS_MARK = [1130, 14323, 14324, 14325];
const EFFECT_SCHOOL_DAMAGE = 2;
const DAMAGE_EFFECTS = [EFFECT_SCHOOL_DAMAGE, 31, 58, 121];
const TARGET_CASTER = 1;
const MOD_DAMAGE = 0;
const MOD_PERIODIC_DAMAGE = 22;
const PHYSICAL = 1;

// The sim config a sheet describes; items, enchants or talents the data lacks are left out.
function sheetConfig(game: GameData, sheet: Sheet, ammoDps: number): SimConfigInput {
  const items: Record<string, number> = {};
  const enchants: Record<string, number> = {};
  const suffixes: Record<string, number> = {};
  for (const g of sheet.gear) {
    const [slotS, idS, enchS, sufS] = g.split(":");
    const slot = SLOTS[Number(slotS)];
    const id = Number(idS);
    if (!slot || !game.items.has(id)) continue;
    items[slot] = id;
    if (enchS && game.enchants.has(Number(enchS))) enchants[slot] = Number(enchS);
    if (sufS && sufS !== "0" && game.suffixes.has(Math.abs(Number(sufS)))) suffixes[slot] = Math.abs(Number(sufS));
  }
  const talents: Record<string, number> = {};
  for (const t of sheet.talents.split(",").filter(Boolean)) {
    const [idS, rankS] = t.split(":");
    const talent = game.data.talents.find((x) => x.spellId === Number(idS));
    if (talent) talents[talent.name] = Number(rankS);
  }
  return {
    name: `sheet ${sheet.ts}`,
    level: sheet.level,
    race: "Troll",
    talents,
    gear: { items, enchants, suffixes, ammoDps },
    // Focused Fire and other "while your pet is active" talents need the pet out.
    pet: { active: !!sheet.pet, family: sheet.pet?.family ?? "Cat" },
    fight: { iterations: 1 },
    rotation: { actions: [] },
  };
}

// A fight that only answers questions: its rolls sit at the middle of their range.
function probeFight(game: GameData, ch: Character): Fight {
  const fight = new Fight(ch, game, new Rotation(ch, game), 1000, "audit", new Set());
  const mid = { next: () => 0.5, range: (a: number, b: number) => (a + b) / 2, chance: () => false, int: () => 0 };
  (fight as unknown as { rng: { stream: () => unknown } }).rng.stream = () => mid;
  return fight;
}

function applySpells(game: GameData, fight: Fight, ids: number[]): void {
  for (const id of ids) {
    const spell = game.data.spells[String(id)];
    if (spell) (fight as unknown as { applyAuras: (s: Spell, e: null, d?: number) => void }).applyAuras(spell, null, Infinity);
  }
}

// The character a sheet describes, its attack power the sheet's own and its arrows read off the
// sheet's damage range: (weapon + arrows x speed + attack power / 14 x speed) x damage done.
function sheetCharacter(game: GameData, sheet: Sheet, cache: Map<number, Character | null>): Character | undefined {
  const cached = cache.get(sheet.ts);
  if (cached !== undefined) return cached ?? undefined;
  const rangedId = Number(sheet.gear.find((g) => g.startsWith("18:"))?.split(":")[1]);
  let ch: Character | null = null;
  if (game.items.has(rangedId) && sheet.rangedSpeed > 0) {
    try {
      const base = buildCharacter(game.data, game.overrides, game.items, game.enchants, SimConfig.parse(sheetConfig(game, sheet, 0)), game.suffixes);
      const f = probeFight(game, base);
      const w = base.rangedWeapon;
      const apPerDps = game.overrides.formula.attackPowerPerDps.value;
      const ammoDps = Math.max(0, (sheet.rangedMin / f.calc.damageDone(PHYSICAL) - w.min - (sheet.rap / apPerDps) * w.speed) / w.speed);
      const config = SimConfig.parse(sheetConfig(game, sheet, Math.round(ammoDps * 2) / 2));
      ch = {
        ...base,
        config,
        rangedAttackPower: base.rangedAttackPower + (sheet.rap - f.calc.ownRangedAttackPower()),
        meleeAttackPower: base.meleeAttackPower + (sheet.ap - f.calc.meleeAttackPower()),
      };
    } catch {
      ch = null;
    }
  }
  cache.set(sheet.ts, ch);
  return ch ?? undefined;
}

type Hit = { event: string; spell: Spell | null; level: number; armor: number };

// The engine's damage before armor and its armor multiplier for one non-crit hit.
function expected(game: GameData, ch: Character, hit: Hit, auras: number[]): { pre: number; armor: number } | undefined {
  // A type nothing applies to: versus-type bonuses (Improved Tracking, Beast Slaying) are left out.
  const config = { ...ch.config, target: { ...ch.config.target, level: Math.max(1, Math.min(63, hit.level)), armor: hit.armor, creatureType: "mechanical" as const } };
  const fight = probeFight(game, { ...ch, config });
  applySpells(game, fight, auras);
  const c = fight.calc;
  const inner = fight as unknown as { spellDamage: (s: Spell, e: unknown[]) => number; meleeWeaponDamage: (w: unknown, sp: number) => number };
  if (hit.event === "SWING_DAMAGE") {
    const w = ch.mainHand;
    return w ? { pre: inner.meleeWeaponDamage(w, w.speed) * c.damageDone(PHYSICAL), armor: c.ownArmorMultiplier() } : undefined;
  }
  const spell = hit.spell;
  if (!spell) return undefined;
  if (hit.event === "SPELL_PERIODIC_DAMAGE") {
    // A tick as the engine snapshots it, with periodic modifiers (Improved Stings) and damage done.
    const e = resolveEffects(spell).find((x) => x.aura === Aura.PeriodicDamage);
    if (!e) return undefined;
    const tick = c.modded(e.value + e.apCoefficient * c.attackPowerFor(spell), spell, MOD_PERIODIC_DAMAGE) * c.damageDone(spell.school);
    return { pre: tick, armor: 1 };
  }
  const effects = resolveEffects(spell).filter((e) => DAMAGE_EFFECTS.includes(e.effect) && e.implicitTarget[0] !== TARGET_CASTER);
  if (effects.length === 0) return undefined;
  const pre = c.modded(inner.spellDamage(spell, effects), spell, MOD_DAMAGE) * c.damageDone(spell.school);
  return { pre, armor: spell.school === PHYSICAL ? c.ownArmorMultiplier() : 1 };
}

export type ReplayRow = {
  ts: number;
  ability: string;
  target: string;
  marked: boolean;
  // Damage before armor, logged and from the engine; armor multiplier, logged and from the engine.
  observed: number;
  expected: number;
  armorObserved: number;
  armorExpected: number;
};

export function replay(game: GameData, db: Database, hunter: string, from = 0): { rows: ReplayRow[]; skipped: Record<string, number> } {
  const sheetAt = sheetsAt(db);
  const cache = new Map<number, Character | null>();
  const skipped: Record<string, number> = {};
  const skip = (why: string) => (skipped[why] = (skipped[why] ?? 0) + 1);
  const statAuras = (ids: Iterable<number>) => [...new Set([...ids].filter((id) => !NO_STATS.has(id) && !LOG_HIDDEN.has(id)))].sort((a, b) => a - b).join(",");
  const events = db
    .query<Record<string, string | number | null>, [string, string, number]>(
      `SELECT ts, event, src, dst, dst_name, spell_id, spell_name, st_level, st_armor, amount, unmitigated,
              crit, glancing, crushing, resisted, blocked, absorbed
       FROM events WHERE (src = ? OR dst = ? OR spell_id IN (${HUNTERS_MARK.join(",")})) AND ts >= ? ORDER BY ts`,
    )
    .all(hunter, hunter, from);
  const auras = new Set<number>();
  const marks = new Set<string>();
  const rows: ReplayRow[] = [];
  for (const e of events) {
    const ev = e.event as string;
    const spellId = e.spell_id as number | null;
    if (ev.startsWith("SPELL_AURA") && spellId) {
      const gone = ev === "SPELL_AURA_REMOVED";
      if (HUNTERS_MARK.includes(spellId)) gone ? marks.delete(e.dst as string) : marks.add(e.dst as string);
      else if (e.dst === hunter) gone ? auras.delete(spellId) : auras.add(spellId);
      continue;
    }
    if (e.src !== hunter || !["RANGE_DAMAGE", "SPELL_DAMAGE", "SWING_DAMAGE", "SPELL_PERIODIC_DAMAGE"].includes(ev)) continue;
    if (e.crit || e.glancing || e.crushing || e.resisted || e.blocked || e.absorbed) continue;
    const unmitigated = e.unmitigated as number | null;
    if (!unmitigated || !e.amount || e.st_level == null || e.st_armor == null) {
      skip("no advanced block");
      continue;
    }
    const sheet = sheetAt(hunter, e.ts as number);
    if (!sheet) {
      skip("no sheet");
      continue;
    }
    if (statAuras(auras) !== statAuras(sheet.buffs)) {
      skip("auras differ from the sheet");
      continue;
    }
    const ch = sheetCharacter(game, sheet, cache);
    if (!ch) {
      skip("ranged weapon unknown");
      continue;
    }
    const hit: Hit = {
      event: ev,
      spell: ev === "SWING_DAMAGE" ? null : (game.data.spells[String(spellId)] ?? null),
      level: e.st_level as number,
      armor: e.st_armor as number,
    };
    const applied = [...auras].filter((id) => NO_STATS.has(id));
    // Another hunter's Mark is taken to be the rank this hunter knows.
    const markId = marks.has(e.dst as string) ? ch.abilities.get("hunters_mark")?.id : undefined;
    const x = expected(game, ch, hit, markId ? [...applied, markId] : applied);
    if (!x) {
      skip("not modelled");
      continue;
    }
    rows.push({
      ts: e.ts as number,
      ability: ev === "SWING_DAMAGE" ? "Melee" : ((e.spell_name as string) ?? "?"),
      target: (e.dst_name as string) ?? "?",
      marked: !!markId,
      observed: unmitigated,
      expected: x.pre,
      armorObserved: (e.amount as number) / unmitigated,
      armorExpected: x.armor,
    });
  }
  return { rows, skipped };
}

export type AuditLine = { ability: string; group: string; hits: number; ratio: number; ci: number; armor: number | undefined };

// Per ability, the logged damage before armor over the engine's, on plain targets (marked and
// unmarked apart for shots) and on beasts, and the armor multiplier logged over the engine's.
export function summarize(rows: ReplayRow[]): { lines: AuditLine[]; plain: number; beasts: number } {
  const byTarget = new Map<string, number[]>();
  for (const r of rows) if (r.ability === "Arcane Shot") byTarget.set(r.target, [...(byTarget.get(r.target) ?? []), r.observed / r.expected]);
  const kind = new Map<string, "plain" | "beast">();
  for (const [t, v] of byTarget) {
    const m = median(v);
    if (m < 1.02) kind.set(t, "plain");
    else if (m > 1.03 && m < 1.07) kind.set(t, "beast");
  }
  const groups = new Map<string, ReplayRow[]>();
  for (const r of rows) {
    const k = kind.get(r.target);
    if (!k) continue;
    const key = `${r.ability}|${k}${k === "plain" ? (r.marked ? ", marked" : ", unmarked") : ""}`;
    groups.set(key, [...(groups.get(key) ?? []), r]);
  }
  const lines: AuditLine[] = [];
  for (const [key, rs] of groups) {
    if (rs.length < 10) continue;
    const [ability, group] = key.split("|") as [string, string];
    const q = rs.map((r) => r.observed / r.expected);
    const mean = q.reduce((a, b) => a + b, 0) / q.length;
    const sd = Math.sqrt(q.reduce((a, b) => a + (b - mean) ** 2, 0) / Math.max(1, q.length - 1));
    const armored = rs.filter((r) => r.armorExpected < 1 && r.observed >= 100);
    lines.push({
      ability,
      group,
      hits: rs.length,
      ratio: mean,
      ci: (1.96 * sd) / Math.sqrt(q.length),
      armor: armored.length >= 10 ? median(armored.map((r) => r.armorObserved / r.armorExpected)) : undefined,
    });
  }
  lines.sort((a, b) => b.hits - a.hits);
  return { lines, plain: [...kind.values()].filter((k) => k === "plain").length, beasts: [...kind.values()].filter((k) => k === "beast").length };
}

function median(xs: number[]): number {
  const s = [...xs].sort((a, b) => a - b);
  const m = s.length >> 1;
  return s.length % 2 ? s[m]! : (s[m - 1]! + s[m]!) / 2;
}
