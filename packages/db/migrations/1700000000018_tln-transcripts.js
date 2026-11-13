export const shorthands = undefined;

// The Last Naming's IF version: a player who opts in (character creation's
// first page) has their game's transcript kept -- everything typed, what
// the game made of it, and what it answered -- one row per game, each save
// overwriting the last (packages/transcripts-server). finished: played to
// the end of what there is, with result (score, errands, how it ended).
// No account, no IP: the id is the game's own, made in the browser.
export function up(pgm) {
  pgm.createTable('tln_transcripts', {
    id: { type: 'uuid', primaryKey: true },
    transcript: { type: 'jsonb', notNull: true },
    finished: { type: 'boolean', notNull: true, default: false },
    result: { type: 'jsonb' },
    created_at: { type: 'timestamptz', notNull: true, default: pgm.func('now()') },
    updated_at: { type: 'timestamptz', notNull: true, default: pgm.func('now()') },
  });
  pgm.createIndex('tln_transcripts', 'updated_at');
}

export function down(pgm) {
  pgm.dropTable('tln_transcripts');
}
