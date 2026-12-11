// Row shapes: an object keyed by column name, or an array.

import { SmartWireError } from "./errors";
import type { Column, Value } from "./types";

/**
 * The keys of an object row. Two columns with the same name would lose a
 * value in silence, so they throw: use rowMode "array" or a column alias.
 */
export function objectKeys(columns: Column[]): string[] {
  const seen = new Set<string>();
  for (const c of columns) {
    if (seen.has(c.name)) {
      throw new SmartWireError(`two result columns have the name '${c.name}'; an object row would lose one value. ` +
        'Give one an alias (AS), or use rowMode "array"');
    }
    seen.add(c.name);
  }
  return columns.map((c) => c.name);
}

export function toObject(keys: string[], row: Value[]): Record<string, Value> {
  const o: Record<string, Value> = {};
  for (let i = 0; i < keys.length; i++) o[keys[i]] = row[i];
  return o;
}

