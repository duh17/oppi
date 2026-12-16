// pi-durable's portable SQLite core over the host's system SQLite (`__native.sqlite*`): one connection to the store
// the host configured, on the JS thread. Native calls are synchronous; the promises keep transactions exclusive,
// as chord's Node adapter does.
import type { SqliteDatabase, SqliteExecutor, SqliteValue } from "@earendil-works/chord/sqlite";

const enum Mode {
	Run = 0,
	Counted = 1,
	Get = 2,
	All = 3,
}

const ignore = () => {};

function bindable(params: SqliteValue[]): NativeSqliteValue[] {
	for (let index = 0; index < params.length; index++) {
		const value = params[index];
		if (typeof value === "bigint") {
			if (value > BigInt(Number.MAX_SAFE_INTEGER) || value < BigInt(Number.MIN_SAFE_INTEGER)) {
				throw new RangeError("PiDeviceKit SQLite binds integers within 2^53");
			}
			params[index] = Number(value);
		}
	}
	return params as NativeSqliteValue[];
}

class NativeExecutor implements SqliteExecutor {
	constructor(private readonly scope?: { active: boolean }) {}
	protected check() {
		if (this.scope && !this.scope.active) throw new Error("SQLite transaction handle is no longer active");
	}
	async exec(sql: string): Promise<void> {
		this.check();
		__native.sqliteExec(sql);
	}
	async run(sql: string, ...params: SqliteValue[]): Promise<void> {
		this.check();
		__native.sqliteQuery(sql, bindable(params), Mode.Run);
	}
	async runCounted(sql: string, ...params: SqliteValue[]): Promise<number> {
		this.check();
		return __native.sqliteQuery(sql, bindable(params), Mode.Counted) as number;
	}
	async get<T extends object>(sql: string, ...params: SqliteValue[]): Promise<T | undefined> {
		this.check();
		return (__native.sqliteQuery(sql, bindable(params), Mode.Get) ?? undefined) as T | undefined;
	}
	async all<T extends object>(sql: string, ...params: SqliteValue[]): Promise<T[]> {
		this.check();
		return __native.sqliteQuery(sql, bindable(params), Mode.All) as T[];
	}
}

/** `SqliteDatabase` over the native connection. Operations queue behind a running transaction. */
export class NativeSqliteDatabase extends NativeExecutor implements SqliteDatabase {
	#tail: Promise<unknown> = Promise.resolve();
	#pending = 0;

	constructor() {
		super();
		__native.sqliteOpen();
	}

	#queued<T>(operation: () => Promise<T>): Promise<T> {
		return this.#pending === 0 ? operation() : this.#enqueue(operation);
	}

	#enqueue<T>(operation: () => Promise<T>): Promise<T> {
		this.#pending++;
		const settled = this.#tail.then(operation).finally(() => {
			this.#pending--;
		});
		this.#tail = settled.then(ignore, ignore);
		return settled;
	}

	override exec(sql: string) {
		return this.#queued(() => super.exec(sql));
	}
	override run(sql: string, ...params: SqliteValue[]) {
		return this.#queued(() => super.run(sql, ...params));
	}
	override runCounted(sql: string, ...params: SqliteValue[]) {
		return this.#queued(() => super.runCounted(sql, ...params));
	}
	override get<T extends object>(sql: string, ...params: SqliteValue[]) {
		return this.#queued(() => super.get<T>(sql, ...params));
	}
	override all<T extends object>(sql: string, ...params: SqliteValue[]) {
		return this.#queued(() => super.all<T>(sql, ...params));
	}

	transaction<T>(callback: (transaction: SqliteExecutor) => Promise<T>): Promise<T> {
		return this.#enqueue(async () => {
			__native.sqliteExec("BEGIN IMMEDIATE");
			const scope = { active: true };
			try {
				const result = await callback(new NativeExecutor(scope));
				scope.active = false;
				__native.sqliteExec("COMMIT");
				return result;
			} catch (error) {
				scope.active = false;
				try {
					__native.sqliteExec("ROLLBACK");
				} catch (rollbackError) {
					throw new AggregateError([error, rollbackError], "SQLite transaction failed and rollback failed");
				}
				throw error;
			}
		});
	}

	close(): Promise<void> {
		return this.#enqueue(async () => {
			__native.sqliteClose();
		});
	}
}
