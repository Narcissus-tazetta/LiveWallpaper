import { createExecutionContext, env, fetchMock, waitOnExecutionContext } from "cloudflare:test";
import { zipSync } from "fflate";
import { beforeAll, beforeEach, describe, expect, it, vi } from "vitest";
import { ORPHAN_UPLOAD_GRACE_SECONDS, UPLOAD_WINDOW_MS } from "../src/constants";
import worker from "../src/index";
import { applyReviewDecision } from "../src/review-decision";
// Workers環境にはnode:fsが無いため、Viteの?raw importでビルド時にschema.sqlの
// 内容を文字列として取り込む(本番のスキーマ管理方法=schema.sqlはそのまま)。
import schema from "../schema.sql?raw";

const ADMIN_KEY = "test-admin-key-fixture";

beforeAll(async () => {
	// D1のexec()は1行=1文として扱うため複数行のCREATE TABLEを解釈できない。
	// ";"区切りで文単位に分割し、prepare().run()で1文ずつ流す。
	const statements = schema
		.split(";")
		.map((s) => s.trim())
		.filter((s) => s.length > 0);
	for (const stmt of statements) {
		await env.STORE_DB.prepare(stmt).run();
	}
});

beforeEach(() => {
	fetchMock.activate();
	fetchMock.disableNetConnect();
});

/// worker.fetch()を直接呼び、ctx.waitUntil()された審査メール送信が完了するまで
/// 待ってからレスポンスを返す(SELF.fetchと違いwaitUntilの完了を保証できるため、
/// モックしたResend呼び出しからトークンを確実に読み取れる)。
async function callWorker(request: Request): Promise<Response> {
	const ctx = createExecutionContext();
	const res = await worker.fetch(request, env, ctx);
	await waitOnExecutionContext(ctx);
	return res;
}

/// Resendへの審査メール送信をモックし、本文に埋め込まれた審査URLから生トークンを
/// 抜き出せるようにする。実際の管理者がメールから得るのと同じ経路でトークンを
/// 取得することで、テストがDB内部実装(ハッシュ化)に依存しないようにしている。
///
/// fetchMockの登録済みインターセプターは「テストファイル単位」でしかリセットされない
/// (テストごとではない)ため、.persist()で使い回すと前のテストの捕獲用クロージャが
/// 後続テストの呼び出しを横取りしてしまう。1回消費されると自動的にキューから
/// 外れる非persistのインターセプターを、期待する呼び出し回数分だけ積む方式にする。
function mockResendEmail() {
	const tokens: string[] = [];
	function queueOne() {
		fetchMock
			.get("https://api.resend.com")
			.intercept({ path: "/emails", method: "POST" })
			.reply(200, (opts) => {
				const payload = JSON.parse(opts.body as string) as { text: string };
				const match = payload.text.match(/\/admin\/review\/([\w-]+)/);
				tokens.push(match ? match[1] : "");
				return JSON.stringify({ id: "test-email-id" });
			});
	}
	queueOne();
	return {
		getToken: (index = 0) => tokens[index] ?? "",
		queueAnother: queueOne,
	};
}

/// Most tests review right after submitting; move the entry past the window in which its
/// presigned upload URLs could still replace the stored bytes.
async function closeUploadWindow(id: string) {
	const row = await env.STORE_DB.prepare("SELECT created_at FROM store_entries WHERE id = ?")
		.bind(id)
		.first<{ created_at: string }>();
	if (!row) return;
	const backdated = new Date(new Date(row.created_at).getTime() - UPLOAD_WINDOW_MS).toISOString();
	await env.STORE_DB.prepare("UPDATE store_entries SET created_at = ? WHERE id = ?").bind(backdated, id).run();
}

async function submitEntry(
	overrides: {
		id?: string;
		title?: string;
		author?: string;
		description?: string;
		license?: string;
		uploadWindowOpen?: boolean;
		ip?: string;
	} = {},
) {
	const id = overrides.id ?? crypto.randomUUID();
	const objectKey = `packages/${id}.lwpkg`;
	const bytes = new TextEncoder().encode("fake package bytes");
	await env.STORE_BUCKET.put(objectKey, bytes);

	const res = await callWorker(
		new Request("https://store.example.com/submit", {
			method: "POST",
			headers: { "content-type": "application/json", "cf-connecting-ip": overrides.ip ?? id },
			body: JSON.stringify({
				id,
				title: overrides.title ?? "Test Title",
				author: overrides.author ?? "Test Author",
				description: overrides.description,
				license: overrides.license,
				sha256: "d".repeat(64),
				sizeBytes: bytes.byteLength,
				objectKey,
			}),
		}),
	);
	if (!overrides.uploadWindowOpen) await closeUploadWindow(id);
	return { res, id };
}

/// withdrawテスト用: /submitのレスポンスからwithdrawTokenを読み取って返す。
/// submitEntry()はレスポンスボディを呼び出し側に委ねる(既存テストが自分で
/// res.json()する前提)ため、ここでは別に自前でsubmitしてボディを消費する。
async function submitEntryForWithdraw(): Promise<{
	id: string;
	objectKey: string;
	withdrawToken: string;
}> {
	const id = crypto.randomUUID();
	const objectKey = `packages/${id}.lwpkg`;
	const bytes = new TextEncoder().encode("fake package bytes");
	await env.STORE_BUCKET.put(objectKey, bytes);

	const res = await callWorker(
		new Request("https://store.example.com/submit", {
			method: "POST",
			headers: { "content-type": "application/json" },
			body: JSON.stringify({
				id,
				title: "Withdraw Test",
				author: "Test Author",
				sha256: "d".repeat(64),
				sizeBytes: bytes.byteLength,
				objectKey,
			}),
		}),
	);
	const json = (await res.json()) as { withdrawToken: string };
	await closeUploadWindow(id);
	return { id, objectKey, withdrawToken: json.withdrawToken };
}

/// /admin/review/:token/video のテスト用に、動画バイト列を含む本物のZIP(.lwpkg相当)
/// を組み立ててsubmitする。PackageExporter/PackageArchiveWriter が実際に作る
/// content/videos/<id>.mp4 という配置(--keepParentでcontent/を持つZIP)を再現する。
async function submitEntryWithVideo(videoBytes: Uint8Array): Promise<{ res: Response; id: string }> {
	const id = crypto.randomUUID();
	const objectKey = `packages/${id}.lwpkg`;
	const zipBytes = zipSync({
		"content/metadata.json": new TextEncoder().encode("{}"),
		"content/videos/some-video-id.mp4": videoBytes,
	});
	await env.STORE_BUCKET.put(objectKey, zipBytes);

	const res = await callWorker(
		new Request("https://store.example.com/submit", {
			method: "POST",
			headers: { "content-type": "application/json" },
			body: JSON.stringify({
				id,
				title: "Video Test",
				author: "Test Author",
				sha256: "d".repeat(64),
				sizeBytes: zipBytes.byteLength,
				objectKey,
			}),
		}),
	);
	await closeUploadWindow(id);
	return { res, id };
}

function decideRequest(token: string, action: "approve" | "reject"): Request {
	return new Request(`https://store.example.com/admin/review/${token}/decide`, {
		method: "POST",
		headers: { "content-type": "application/x-www-form-urlencoded" },
		body: `action=${action}`,
	});
}

async function entryStatus(id: string): Promise<string | undefined> {
	const row = await env.STORE_DB.prepare("SELECT status FROM store_entries WHERE id = ?")
		.bind(id)
		.first<{ status: string }>();
	return row?.status;
}

describe("store submission review flow", () => {
	it.each([
		["/upload-url", "POST"],
		["/submit", "POST"],
		["/report", "POST"],
		["/entries/test/withdraw", "DELETE"],
	])("rejects a null JSON body at %s", async (path, method) => {
		const response = await callWorker(
			new Request(`https://store.example.com${path}`, {
				method,
				headers: { "content-type": "application/json", "cf-connecting-ip": crypto.randomUUID() },
				body: "null",
			}),
		);
		expect(response.status).toBe(400);
	});

	it("can retry a report when updating the count fails", async () => {
		const mock = mockResendEmail();
		const { id } = await submitEntry();
		const approved = await callWorker(
			new Request(`https://store.example.com/admin/entries/${id}/approve`, {
				method: "POST",
				headers: { "x-admin-key": ADMIN_KEY, "cf-connecting-ip": id },
			}),
		);
		expect(approved.status).toBe(200);
		const report = (reporterIP = id) =>
			callWorker(
				new Request("https://store.example.com/report", {
					method: "POST",
					headers: { "content-type": "application/json", "cf-connecting-ip": reporterIP },
					body: JSON.stringify({ entryId: id }),
				}),
			);
		await env.STORE_DB.prepare(
			`CREATE TRIGGER fail_report_count BEFORE UPDATE OF report_count ON store_entries
			 BEGIN SELECT RAISE(ABORT, 'test report write failure'); END`,
		).run();
		try {
			await expect(report()).rejects.toThrow("test report write failure");
		} finally {
			await env.STORE_DB.prepare("DROP TRIGGER fail_report_count").run();
		}
		mock.queueAnother();
		const retry = await report();
		expect(retry.status).toBe(200);
		expect(await retry.json()).toEqual({ ok: true, reportCount: 1 });
		const duplicate = await report();
		expect(duplicate.status).toBe(200);
		expect(await duplicate.json()).toEqual({ ok: true, reportCount: 1 });
		for (const count of [2, 3]) {
			mock.queueAnother();
			const additional = await report(crypto.randomUUID());
			expect(additional.status).toBe(200);
			expect(await additional.json()).toEqual({ ok: true, reportCount: count });
		}
		expect(await entryStatus(id)).toBe("pending");

		const decide = (action: string) =>
			callWorker(
				new Request(`https://store.example.com/admin/entries/${id}/${action}`, {
					method: "POST",
					headers: { "x-admin-key": ADMIN_KEY, "cf-connecting-ip": id },
				}),
			);
		expect((await decide("reject")).status).toBe(409);
		const republished = await decide("approve");
		expect(republished.status).toBe(200);
		expect(await republished.json()).toEqual({ ok: true, status: "published" });
		expect(await entryStatus(id)).toBe("published");
		// A reporter whose report was already reviewed does not count again; a new one does.
		expect(await (await report()).json()).toEqual({ ok: true, reportCount: 0 });
		mock.queueAnother();
		expect(await (await report(crypto.randomUUID())).json()).toEqual({ ok: true, reportCount: 1 });
		expect(await entryStatus(id)).toBe("published");
	});

	it("keeps the current review link valid when creating a replacement fails", async () => {
		const mock = mockResendEmail();
		const { id } = await submitEntry();
		await env.STORE_DB.prepare(
			`CREATE TRIGGER fail_replacement BEFORE INSERT ON store_review_tokens
			 BEGIN SELECT RAISE(ABORT, 'test review token write failure'); END`,
		).run();
		try {
			await expect(
				callWorker(
					new Request(`https://store.example.com/admin/entries/${id}/resend-review`, {
						method: "POST",
						headers: { "x-admin-key": ADMIN_KEY, "cf-connecting-ip": id },
					}),
				),
			).rejects.toThrow("test review token write failure");
		} finally {
			await env.STORE_DB.prepare("DROP TRIGGER fail_replacement").run();
		}
		const approved = await callWorker(
			new Request(`https://store.example.com/admin/review/${mock.getToken()}/decide`, {
				method: "POST",
				body: new URLSearchParams({ action: "approve" }),
			}),
		);
		expect(approved.status).toBe(303);
	});
	it("refuses a repeated submission without deleting the published package", async () => {
		const id = crypto.randomUUID();
		const objectKey = `packages/${id}.lwpkg`;
		const bytes = new TextEncoder().encode("published package");
		await env.STORE_BUCKET.put(objectKey, bytes);
		await env.STORE_DB.prepare(
			"INSERT INTO store_entries (id, title, author, object_key, sha256, size_bytes, created_at) VALUES (?, ?, ?, ?, ?, ?, ?)",
		)
			.bind(id, "Published", "Author", objectKey, "d".repeat(64), bytes.length, new Date().toISOString())
			.run();
		for (const sizeBytes of [1, bytes.length]) {
			const response = await callWorker(
				new Request("https://store.example.com/submit", {
					method: "POST",
					headers: { "content-type": "application/json" },
					body: JSON.stringify({
						id,
						title: "Replacement",
						author: "Other",
						objectKey,
						sha256: "d".repeat(64),
						sizeBytes,
					}),
				}),
			);
			expect(response.status).toBe(409);
			expect(await entryStatus(id)).toBe("published");
			expect(await (await env.STORE_BUCKET.get(objectKey))?.text()).toBe("published package");
		}
	});

	it("leaves an unsubmitted upload intact when the submitted size is wrong", async () => {
		const id = crypto.randomUUID();
		const objectKey = `packages/${id}.lwpkg`;
		await env.STORE_BUCKET.put(objectKey, "uploaded package");
		const response = await callWorker(
			new Request("https://store.example.com/submit", {
				method: "POST",
				headers: { "content-type": "application/json" },
				body: JSON.stringify({ id, title: "Test", author: "Author", objectKey, sha256: "d".repeat(64), sizeBytes: 1 }),
			}),
		);
		expect(response.status).toBe(409);
		expect(await entryStatus(id)).toBeUndefined();
		expect(await env.STORE_BUCKET.head(objectKey)).not.toBeNull();
	});

	it.each(["admin", "withdraw"])("%s deletes reported entries and their dependent records", async (mode) => {
		mockResendEmail();
		const { id, objectKey, withdrawToken } = await submitEntryForWithdraw();
		await env.STORE_DB.prepare("UPDATE store_entries SET status = 'published' WHERE id = ?").bind(id).run();
		await env.STORE_DB.prepare(
			"INSERT INTO store_reports (entry_id, reason, reporter_ip, reported_at) VALUES (?, ?, ?, ?)",
		)
			.bind(id, "Report", "192.0.2.1", new Date().toISOString())
			.run();
		const thumbnailKey = `thumbnails/${id}.jpg`;
		await env.STORE_BUCKET.put(thumbnailKey, "thumbnail");
		await env.STORE_DB.prepare("UPDATE store_entries SET thumbnail_key = ? WHERE id = ?").bind(thumbnailKey, id).run();
		const path = mode === "admin" ? `/admin/entries/${id}` : `/entries/${id}/withdraw`;
		const response = await callWorker(
			new Request(`https://store.example.com${path}`, {
				method: "DELETE",
				headers: { "x-admin-key": ADMIN_KEY, "content-type": "application/json", "cf-connecting-ip": id },
				body: mode === "withdraw" ? JSON.stringify({ token: withdrawToken }) : undefined,
			}),
		);
		expect(response.status).toBe(200);
		expect(await entryStatus(id)).toBeUndefined();
		expect(await env.STORE_BUCKET.head(objectKey)).toBeNull();
		expect(await env.STORE_BUCKET.head(thumbnailKey)).toBeNull();
		for (const table of ["store_reports", "store_review_tokens"]) {
			const row = await env.STORE_DB.prepare(`SELECT COUNT(*) AS n FROM ${table} WHERE entry_id = ?`)
				.bind(id)
				.first<{ n: number }>();
			expect(row?.n).toBe(0);
		}
	});

	it("binds the upload size into the presigned request", async () => {
		const response = await callWorker(
			new Request("https://store.example.com/upload-url", {
				method: "POST",
				headers: { "content-type": "application/json" },
				body: JSON.stringify({ contentType: "application/octet-stream", sizeBytes: 1024 }),
			}),
		);
		expect(response.status).toBe(200);
		const slot = (await response.json()) as { uploadURL: string };
		expect(new URL(slot.uploadURL).searchParams.get("X-Amz-SignedHeaders")?.split(";")).toContain("content-length");
	});
	it("submit creates a 'requested' entry with a one-time review token", async () => {
		const { res, id } = await submitEntry();
		expect(res.status).toBe(200);
		const json = (await res.json()) as { entry: { status: string } };
		expect(json.entry.status).toBe("requested");
		expect(await entryStatus(id)).toBe("requested");

		const tokenRow = await env.STORE_DB.prepare(
			"SELECT consumed_at, expires_at FROM store_review_tokens WHERE entry_id = ?",
		)
			.bind(id)
			.first<{ consumed_at: string | null; expires_at: string }>();
		expect(tokenRow?.consumed_at).toBeNull();
		expect(new Date(tokenRow!.expires_at).getTime()).toBeGreaterThan(Date.now());
	});

	it("rejects a submit whose id doesn't match the objectKey's embedded uuid", async () => {
		const realId = crypto.randomUUID();
		const objectKey = `packages/${realId}.lwpkg`;
		const bytes = new TextEncoder().encode("fake package bytes");
		await env.STORE_BUCKET.put(objectKey, bytes);

		const res = await callWorker(
			new Request("https://store.example.com/submit", {
				method: "POST",
				headers: { "content-type": "application/json" },
				body: JSON.stringify({
					id: crypto.randomUUID(), // 別のuuid = objectKeyと不一致
					title: "Test Title",
					author: "Test Author",
					sha256: "d".repeat(64),
					sizeBytes: bytes.byteLength,
					objectKey,
				}),
			}),
		);
		expect(res.status).toBe(400);
		expect(await entryStatus(realId)).toBeUndefined();
	});

	it("hides 'requested' entries from catalog/download/thumbnail", async () => {
		const { id } = await submitEntry();

		const catalogRes = await callWorker(new Request("https://store.example.com/catalog"));
		const catalogJson = (await catalogRes.json()) as { entries: { id: string }[] };
		expect(catalogJson.entries.find((e) => e.id === id)).toBeUndefined();

		const downloadRes = await callWorker(new Request(`https://store.example.com/download/${id}`));
		expect(downloadRes.status).toBe(404);

		const thumbnailRes = await callWorker(new Request(`https://store.example.com/thumbnail/${id}`));
		expect(thumbnailRes.status).toBe(404);
	});

	it("/entries/:id/status lets the submitter poll status without ADMIN_KEY, unlike /catalog", async () => {
		const { id } = await submitEntry();

		const requested = await callWorker(new Request(`https://store.example.com/entries/${id}/status`));
		expect(requested.status).toBe(200);
		expect((await requested.json()) as { status: string }).toMatchObject({
			id,
			status: "requested",
		});

		await callWorker(
			new Request(`https://store.example.com/admin/entries/${id}/approve`, {
				method: "POST",
				headers: { "x-admin-key": ADMIN_KEY },
			}),
		);
		const published = await callWorker(new Request(`https://store.example.com/entries/${id}/status`));
		expect((await published.json()) as { status: string }).toMatchObject({ status: "published" });

		const missing = await callWorker(new Request(`https://store.example.com/entries/${crypto.randomUUID()}/status`));
		expect(missing.status).toBe(404);
	});

	it("/catalog?q filters by title (case-insensitive substring, LIKE wildcards escaped)", async () => {
		const { id: matchId } = await submitEntry({ title: "Sunset Beach Loop" });
		const { id: otherId } = await submitEntry({ title: "Rainy City Night" });
		for (const id of [matchId, otherId]) {
			await callWorker(
				new Request(`https://store.example.com/admin/entries/${id}/approve`, {
					method: "POST",
					headers: { "x-admin-key": ADMIN_KEY },
				}),
			);
		}

		const res = await callWorker(new Request("https://store.example.com/catalog?q=sunset"));
		const json = (await res.json()) as { entries: { id: string }[] };
		expect(json.entries.map((e) => e.id)).toEqual([matchId]);

		// 検索語に含まれる%はLIKEのワイルドカードとしてではなくリテラルとして扱われる
		// (エスケープしていないと"%"だけで全件ヒットしてしまう)。
		const wildcardRes = await callWorker(new Request("https://store.example.com/catalog?q=%"));
		const wildcardJson = (await wildcardRes.json()) as { entries: { id: string }[] };
		expect(wildcardJson.entries).toHaveLength(0);
	});

	it("/catalog?sort=popular preserves page order when downloads change", async () => {
		const { id: lowId } = await submitEntry({ title: "Low Downloads" });
		const { id: highId } = await submitEntry({ title: "High Downloads" });
		for (const id of [lowId, highId]) {
			await callWorker(
				new Request(`https://store.example.com/admin/entries/${id}/approve`, {
					method: "POST",
					headers: { "x-admin-key": ADMIN_KEY },
				}),
			);
		}
		// R2オブジェクトのストリームを読み切らないまま次のテストに進むと、Workers
		// テストランナーの isolated storage スナップショットが壊れる
		// (see: https://developers.cloudflare.com/workers/testing/vitest-integration/known-issues/#isolated-storage)。
		await (await callWorker(new Request(`https://store.example.com/download/${highId}`))).arrayBuffer();
		await (await callWorker(new Request(`https://store.example.com/download/${highId}`))).arrayBuffer();
		await (await callWorker(new Request(`https://store.example.com/download/${lowId}`))).arrayBuffer();

		const page1 = await callWorker(new Request("https://store.example.com/catalog?sort=popular&limit=1"));
		const page1Json = (await page1.json()) as {
			entries: { id: string }[];
			nextCursor: string | null;
		};
		expect(page1Json.entries.map((e) => e.id)).toEqual([highId]);
		expect(page1Json.nextCursor).toBeTruthy();

		for (let count = 0; count < 2; count++) {
			await (await callWorker(new Request(`https://store.example.com/download/${lowId}`))).arrayBuffer();
		}
		const nextPage = new Request(
			`https://store.example.com/catalog?sort=popular&limit=1&cursor=${encodeURIComponent(page1Json.nextCursor!)}`,
		);
		const page2 = await callWorker(nextPage);
		const page2Json = (await page2.json()) as { entries: { id: string; downloadCount: number }[] };
		expect(page2Json.entries.map((e) => e.id)).toEqual([lowId]);
		expect(page2Json.entries[0].downloadCount).toBe(1);

		await env.STORE_DB.prepare("UPDATE store_entries SET status = 'pending' WHERE id = ?").bind(lowId).run();
		expect((await (await callWorker(nextPage)).json<{ entries: unknown[] }>()).entries).toEqual([]);

		const clock = vi.spyOn(Date, "now").mockReturnValue(Date.now() + 2 * 60 * 60 * 1000);
		try {
			expect((await callWorker(nextPage)).status).toBe(410);
		} finally {
			clock.mockRestore();
		}
	});

	it("/submit issues a one-time withdraw token that lets the submitter self-delete without ADMIN_KEY", async () => {
		const { id, objectKey, withdrawToken } = await submitEntryForWithdraw();

		const withdrawRes = await callWorker(
			new Request(`https://store.example.com/entries/${id}/withdraw`, {
				method: "DELETE",
				headers: { "content-type": "application/json" },
				body: JSON.stringify({ token: withdrawToken }),
			}),
		);
		expect(withdrawRes.status).toBe(200);

		expect(await entryStatus(id)).toBeUndefined();
		expect(await env.STORE_BUCKET.head(objectKey)).toBeNull();
		const remainingTokens = await env.STORE_DB.prepare(
			"SELECT COUNT(*) as n FROM store_review_tokens WHERE entry_id = ?",
		)
			.bind(id)
			.first<{ n: number }>();
		expect(remainingTokens?.n).toBe(0);
	});

	it("withdraw rejects a wrong token and leaves the entry untouched", async () => {
		const { id, objectKey } = await submitEntryForWithdraw();

		const withdrawRes = await callWorker(
			new Request(`https://store.example.com/entries/${id}/withdraw`, {
				method: "DELETE",
				headers: { "content-type": "application/json" },
				body: JSON.stringify({ token: "not-the-real-token" }),
			}),
		);
		expect(withdrawRes.status).toBe(404);

		expect(await entryStatus(id)).toBe("requested");
		expect(await env.STORE_BUCKET.head(objectKey)).not.toBeNull();
	});

	it("withdraw works after publication too, and a second withdraw 404s once the entry is gone", async () => {
		const { id, withdrawToken } = await submitEntryForWithdraw();
		await callWorker(
			new Request(`https://store.example.com/admin/entries/${id}/approve`, {
				method: "POST",
				headers: { "x-admin-key": ADMIN_KEY },
			}),
		);
		expect(await entryStatus(id)).toBe("published");

		const firstWithdraw = await callWorker(
			new Request(`https://store.example.com/entries/${id}/withdraw`, {
				method: "DELETE",
				headers: { "content-type": "application/json" },
				body: JSON.stringify({ token: withdrawToken }),
			}),
		);
		expect(firstWithdraw.status).toBe(200);

		const secondWithdraw = await callWorker(
			new Request(`https://store.example.com/entries/${id}/withdraw`, {
				method: "DELETE",
				headers: { "content-type": "application/json" },
				body: JSON.stringify({ token: withdrawToken }),
			}),
		);
		expect(secondWithdraw.status).toBe(404);
	});

	it("decide is one-time use: a second decision on the same token is rejected", async () => {
		const mock = mockResendEmail();
		const { id } = await submitEntry();
		const token = mock.getToken();
		expect(token).not.toBe("");

		const first = await callWorker(decideRequest(token, "approve"));
		expect(first.status).toBe(303);
		expect(await entryStatus(id)).toBe("published");

		const second = await callWorker(decideRequest(token, "reject"));
		expect(second.status).toBe(410);
		// 2回目は拒否されるので、承認済みのステータスは変わらない。
		expect(await entryStatus(id)).toBe("published");
	});

	it("an expired token is rejected and the review page shows an expired notice", async () => {
		const mock = mockResendEmail();
		const { id } = await submitEntry();
		const token = mock.getToken();

		await env.STORE_DB.prepare("UPDATE store_review_tokens SET expires_at = ? WHERE entry_id = ?")
			.bind(new Date(0).toISOString(), id)
			.run();

		const decideRes = await callWorker(decideRequest(token, "approve"));
		expect(decideRes.status).toBe(410);
		expect(await entryStatus(id)).toBe("requested");

		const pageRes = await callWorker(new Request(`https://store.example.com/admin/review/${token}`));
		expect(pageRes.status).toBe(200);
		expect(await pageRes.text()).toContain("失効しました");
	});

	it("direct ADMIN_KEY approve/reject requires the key and cannot double-decide", async () => {
		const { id } = await submitEntry();

		const unauthed = await callWorker(
			new Request(`https://store.example.com/admin/entries/${id}/approve`, { method: "POST" }),
		);
		expect(unauthed.status).toBe(401);

		const approve = await callWorker(
			new Request(`https://store.example.com/admin/entries/${id}/approve`, {
				method: "POST",
				headers: { "x-admin-key": ADMIN_KEY },
			}),
		);
		expect(approve.status).toBe(200);
		expect(await entryStatus(id)).toBe("published");

		const approveAgain = await callWorker(
			new Request(`https://store.example.com/admin/entries/${id}/approve`, {
				method: "POST",
				headers: { "x-admin-key": ADMIN_KEY },
			}),
		);
		expect(approveAgain.status).toBe(409);

		const rejectAfterApprove = await callWorker(
			new Request(`https://store.example.com/admin/entries/${id}/reject`, {
				method: "POST",
				headers: { "x-admin-key": ADMIN_KEY },
			}),
		);
		expect(rejectAfterApprove.status).toBe(409);
		expect(await entryStatus(id)).toBe("published");
	});

	it("resend-review force-expires the old token and the new one still works", async () => {
		const mock = mockResendEmail();
		const { id } = await submitEntry();
		const oldToken = mock.getToken(0);

		mock.queueAnother();
		const resendRes = await callWorker(
			new Request(`https://store.example.com/admin/entries/${id}/resend-review`, {
				method: "POST",
				headers: { "x-admin-key": ADMIN_KEY },
			}),
		);
		expect(resendRes.status).toBe(200);
		const newToken = mock.getToken(1);
		expect(newToken).not.toBe("");
		expect(newToken).not.toBe(oldToken);

		const oldDecide = await callWorker(decideRequest(oldToken, "approve"));
		expect(oldDecide.status).toBe(410);

		// A cron run may have selected the entry just before the replacement link was stored.
		expect(await applyReviewDecision(env, id, "reject", new Date().toISOString())).toEqual({
			changed: false,
			status: "requested",
		});

		const newDecide = await callWorker(decideRequest(newToken, "approve"));
		expect(newDecide.status).toBe(303);
		expect(await entryStatus(id)).toBe("published");
	});

	it("/admin/requests requires ADMIN_KEY and lists only 'requested' entries", async () => {
		const { id: requestedId } = await submitEntry();
		const { id: approvedId } = await submitEntry();
		await callWorker(
			new Request(`https://store.example.com/admin/entries/${approvedId}/approve`, {
				method: "POST",
				headers: { "x-admin-key": ADMIN_KEY },
			}),
		);

		const unauthed = await callWorker(new Request("https://store.example.com/admin/requests"));
		expect(unauthed.status).toBe(401);

		const res = await callWorker(
			new Request("https://store.example.com/admin/requests", {
				headers: { "x-admin-key": ADMIN_KEY },
			}),
		);
		expect(res.status).toBe(200);
		const json = (await res.json()) as { entries: { id: string }[] };
		const ids = json.entries.map((e) => e.id);
		expect(ids).toContain(requestedId);
		expect(ids).not.toContain(approvedId);
	});

	it("/admin/review/:token/video extracts the video entry out of the .lwpkg zip", async () => {
		const mock = mockResendEmail();
		const videoBytes = new TextEncoder().encode("fake mp4 bytes for review preview");
		await submitEntryWithVideo(videoBytes);
		const token = mock.getToken();

		const res = await callWorker(new Request(`https://store.example.com/admin/review/${token}/video`));
		expect(res.status).toBe(200);
		expect(res.headers.get("content-type")).toBe("video/mp4");
		expect(res.headers.get("accept-ranges")).toBe("bytes");
		const body = new Uint8Array(await res.arrayBuffer());
		expect(body).toEqual(videoBytes);

		// レビューページ自体にも<video>タグが埋め込まれていること。
		const pageRes = await callWorker(new Request(`https://store.example.com/admin/review/${token}`));
		const pageHtml = await pageRes.text();
		expect(pageHtml).toContain(`/admin/review/${token}/video`);
	});

	it("offers the original package when an inline preview cannot be played", async () => {
		const mock = mockResendEmail();
		await submitEntry();
		const review = `https://store.example.com/admin/review/${mock.getToken()}`;
		const page = await callWorker(new Request(review));
		expect(page.status).toBe(200);
		expect((await callWorker(new Request(`${review}/video`))).status).toBe(404);

		expect(await page.text()).toContain(`href="/admin/review/${mock.getToken()}/download"`);
		const original = await callWorker(new Request(`${review}/download`));
		expect(original.status).toBe(200);
		expect(new Uint8Array(await original.arrayBuffer())).toEqual(new TextEncoder().encode("fake package bytes"));
	});

	it("/admin/review/:token/video honors Range requests for scrubbing", async () => {
		const mock = mockResendEmail();
		const videoBytes = new TextEncoder().encode("0123456789abcdefghij");
		await submitEntryWithVideo(videoBytes);
		const token = mock.getToken();

		const res = await callWorker(
			new Request(`https://store.example.com/admin/review/${token}/video`, {
				headers: { range: "bytes=5-9" },
			}),
		);
		expect(res.status).toBe(206);
		expect(res.headers.get("content-range")).toBe(`bytes 5-9/${videoBytes.byteLength}`);
		const body = new Uint8Array(await res.arrayBuffer());
		expect(new TextDecoder().decode(body)).toBe("56789");
	});

	it("/admin/review/:token/video refuses to preview packages over the size cap", async () => {
		const mock = mockResendEmail();
		const { id } = await submitEntryWithVideo(new TextEncoder().encode("small video"));
		const token = mock.getToken();

		await env.STORE_DB.prepare("UPDATE store_entries SET size_bytes = ? WHERE id = ?")
			.bind(200 * 1024 * 1024, id)
			.run();

		const videoRes = await callWorker(new Request(`https://store.example.com/admin/review/${token}/video`));
		expect(videoRes.status).toBe(413);

		const pageRes = await callWorker(new Request(`https://store.example.com/admin/review/${token}`));
		const pageHtml = await pageRes.text();
		expect(pageHtml).toContain("プレビューできません");
		expect(pageHtml).toContain(`/admin/review/${token}/download`);
	});

	it("/admin/review/:token/download streams the raw package even when it's too large to preview and still 'requested'", async () => {
		const mock = mockResendEmail();
		const videoBytes = new TextEncoder().encode("raw package bytes for download fallback");
		const { id } = await submitEntryWithVideo(videoBytes);
		const token = mock.getToken();

		await env.STORE_DB.prepare("UPDATE store_entries SET size_bytes = ? WHERE id = ?")
			.bind(200 * 1024 * 1024, id)
			.run();

		// /download (公開用) はrequestedの間は404になるはず。
		const publicDownload = await callWorker(new Request(`https://store.example.com/download/${id}`));
		expect(publicDownload.status).toBe(404);

		// が、トークン付きのレビュー用downloadは生バイト列をそのまま返す。
		const reviewDownload = await callWorker(new Request(`https://store.example.com/admin/review/${token}/download`));
		expect(reviewDownload.status).toBe(200);
		const body = new Uint8Array(await reviewDownload.arrayBuffer());
		expect(body.byteLength).toBeGreaterThan(0);
	});

	it("rejecting an entry deletes its R2 objects (video + thumbnail)", async () => {
		const mock = mockResendEmail();
		const { id } = await submitEntry();
		const token = mock.getToken();

		const objectKey = `packages/${id}.lwpkg`;
		const thumbnailKey = `thumbnails/${id}.jpg`;
		await env.STORE_BUCKET.put(thumbnailKey, new TextEncoder().encode("thumb"));
		await env.STORE_DB.prepare("UPDATE store_entries SET thumbnail_key = ? WHERE id = ?").bind(thumbnailKey, id).run();

		expect(await env.STORE_BUCKET.head(objectKey)).not.toBeNull();
		expect(await env.STORE_BUCKET.head(thumbnailKey)).not.toBeNull();

		const decideRes = await callWorker(decideRequest(token, "reject"));
		expect(decideRes.status).toBe(303);
		expect(await entryStatus(id)).toBe("rejected");

		expect(await env.STORE_BUCKET.head(objectKey)).toBeNull();
		expect(await env.STORE_BUCKET.head(thumbnailKey)).toBeNull();
	});

	it("recording the review-token action stays consistent regardless of which path decided the entry", async () => {
		// ADMIN_KEY直叩き(admin.sh)経由でも、トークンのaction列が実際の結果に
		// 同期されること(#7)。
		mockResendEmail();
		const { id } = await submitEntry();

		await callWorker(
			new Request(`https://store.example.com/admin/entries/${id}/approve`, {
				method: "POST",
				headers: { "x-admin-key": ADMIN_KEY },
			}),
		);

		const tokenRow = await env.STORE_DB.prepare(
			"SELECT consumed_at, action FROM store_review_tokens WHERE entry_id = ?",
		)
			.bind(id)
			.first<{ consumed_at: string | null; action: string | null }>();
		expect(tokenRow?.consumed_at).not.toBeNull();
		expect(tokenRow?.action).toBe("published");
	});

	it("an ADMIN_KEY decision immediately closes out the entry's outstanding email token, so a later decide on it is rejected rather than silently no-oping", async () => {
		const mock = mockResendEmail();
		const { id } = await submitEntry();
		const token = mock.getToken();

		// 先にADMIN_KEY経由で承認が確定する。applyReviewDecisionが未消費トークンを
		// 同期的にconsumed_at/action済みにするため、そのトークンはこの時点で
		// 既に使用済み扱いになる。
		await callWorker(
			new Request(`https://store.example.com/admin/entries/${id}/approve`, {
				method: "POST",
				headers: { "x-admin-key": ADMIN_KEY },
			}),
		);

		const decideRes = await callWorker(decideRequest(token, "reject"));
		// トークンは既に(ADMIN_KEY側の決定に伴って)消費済みなので、この却下は
		// 410で拒否される — エントリは承認済みのまま変わらない。
		expect(decideRes.status).toBe(410);
		expect(await entryStatus(id)).toBe("published");

		const tokenRow = await env.STORE_DB.prepare("SELECT action FROM store_review_tokens WHERE entry_id = ?")
			.bind(id)
			.first<{ action: string | null }>();
		// 記録されるactionは要求されなかった"reject"ではなく実際の結果("published")。
		expect(tokenRow?.action).toBe("published");
	});

	it("rejects oversized metadata at submit even if a presigned slot was obtained with a smaller claim", async () => {
		const id = crypto.randomUUID();
		const objectKey = `packages/${id}.lwpkg`;
		await env.STORE_BUCKET.put(objectKey, new Uint8Array([1]));
		const res = await callWorker(
			new Request("https://store.example.com/submit", {
				method: "POST",
				headers: { "content-type": "application/json" },
				body: JSON.stringify({
					id,
					title: "Oversized",
					author: "Tester",
					sha256: "a".repeat(64),
					sizeBytes: 500 * 1024 * 1024 + 1,
					objectKey,
				}),
			}),
		);
		expect(res.status).toBe(413);
	});

	it("does not allow reports to mutate requested or rejected entries", async () => {
		const mock = mockResendEmail();
		const { id } = await submitEntry();
		void mock;
		const report = () =>
			callWorker(
				new Request("https://store.example.com/report", {
					method: "POST",
					headers: { "content-type": "application/json", "cf-connecting-ip": crypto.randomUUID() },
					body: JSON.stringify({ entryId: id, reason: "test" }),
				}),
			);
		expect((await report()).status).toBe(404);
		await callWorker(
			new Request(`https://store.example.com/admin/entries/${id}/reject`, {
				method: "POST",
				headers: { "x-admin-key": ADMIN_KEY },
			}),
		);
		expect((await report()).status).toBe(404);
		expect(await entryStatus(id)).toBe("rejected");
	});

	it("newest pagination keeps every entry when timestamps are identical", async () => {
		const ids: string[] = [];
		for (let i = 0; i < 3; i++) {
			const { id } = await submitEntry({ title: `Same Time ${i}` });
			ids.push(id);
			await callWorker(
				new Request(`https://store.example.com/admin/entries/${id}/approve`, {
					method: "POST",
					headers: { "x-admin-key": ADMIN_KEY },
				}),
			);
			await env.STORE_DB.prepare("UPDATE store_entries SET created_at = ? WHERE id = ?")
				.bind("2026-01-01T00:00:00.000Z", id)
				.run();
		}
		const seen: string[] = [];
		let cursor: string | null = null;
		do {
			const url = new URL("https://store.example.com/catalog");
			url.searchParams.set("limit", "1");
			url.searchParams.set("q", "Same Time");
			if (cursor) url.searchParams.set("cursor", cursor);
			const json = (await (await callWorker(new Request(url))).json()) as {
				entries: { id: string }[];
				nextCursor: string | null;
			};
			seen.push(...json.entries.map((entry) => entry.id));
			cursor = json.nextCursor;
		} while (cursor);
		expect(new Set(seen)).toEqual(new Set(ids));
	});

	it("refuses a small ZIP whose video expands beyond the preview cap", async () => {
		const hugeVideo = new Uint8Array(48 * 1024 * 1024 + 1);
		const mock = mockResendEmail();
		await submitEntryWithVideo(hugeVideo);
		const token = mock.getToken();
		const res = await callWorker(new Request(`https://store.example.com/admin/review/${token}/video`));
		expect(res.status).toBe(404);
	});

	it("scheduled() auto-rejects 'requested' entries whose review tokens have all expired", async () => {
		const mock = mockResendEmail();
		const { id: staleId } = await submitEntry({ title: "Stale" });
		const { id: freshId } = await submitEntry({ title: "Fresh" });
		void mock;

		await env.STORE_DB.prepare("UPDATE store_review_tokens SET expires_at = ? WHERE entry_id = ?")
			.bind(new Date(0).toISOString(), staleId)
			.run();

		await worker.scheduled({ cron: "0 * * * *", scheduledTime: Date.now(), noRetry: () => {} } as never, env);

		expect(await entryStatus(staleId)).toBe("rejected");
		expect(await entryStatus(freshId)).toBe("requested");
	});

	it("scheduled cleanup removes a leftover rejected upload and keeps its status", async () => {
		mockResendEmail();
		const { id } = await submitEntry();
		const key = `packages/${id}.lwpkg`;
		await applyReviewDecision(env, id, "reject");
		await env.STORE_BUCKET.put(key, "leftover package");
		const uploaded = await env.STORE_BUCKET.head(key);
		const now = uploaded!.uploaded.getTime() + (ORPHAN_UPLOAD_GRACE_SECONDS + 1) * 1000;
		const clock = vi.spyOn(Date, "now").mockReturnValue(now);
		try {
			await worker.scheduled({ cron: "0 * * * *", scheduledTime: now, noRetry: () => {} } as never, env);
		} finally {
			clock.mockRestore();
		}
		expect(await env.STORE_BUCKET.head(key)).toBeNull();
		expect(await entryStatus(id)).toBe("rejected");
	});

	it("holds review previews and approval until the submitter's upload URLs have expired", async () => {
		const mock = mockResendEmail();
		const { id } = await submitEntry({ uploadWindowOpen: true });
		const token = mock.getToken();

		const page = await callWorker(new Request(`https://store.example.com/admin/review/${token}`));
		const html = await page.text();
		expect(html).toContain("審査できません");
		expect(html).not.toContain("/decide");
		for (const path of ["video", "download"]) {
			const res = await callWorker(new Request(`https://store.example.com/admin/review/${token}/${path}`));
			expect(res.status).toBe(409);
		}

		expect((await callWorker(decideRequest(token, "approve"))).status).toBe(409);
		const direct = await callWorker(
			new Request(`https://store.example.com/admin/entries/${id}/approve`, {
				method: "POST",
				// The admin rate-limit bucket is shared with earlier tests in this file.
				headers: { "x-admin-key": ADMIN_KEY, "cf-connecting-ip": "203.0.113.9" },
			}),
		);
		expect(direct.status).toBe(409);
		expect(await entryStatus(id)).toBe("requested");

		await closeUploadWindow(id);
		expect((await callWorker(decideRequest(token, "approve"))).status).toBe(303);
		expect(await entryStatus(id)).toBe("published");
	});

	it("allows rejecting while the upload window is still open", async () => {
		const mock = mockResendEmail();
		const { id } = await submitEntry({ uploadWindowOpen: true });
		expect((await callWorker(decideRequest(mock.getToken(), "reject"))).status).toBe(303);
		expect(await entryStatus(id)).toBe("rejected");
	});

	it("rejects an over-long description at submit", async () => {
		const { res } = await submitEntry({ description: "x".repeat(2001) });
		expect(res.status).toBe(400);
	});

	it("rejects newlines in title, author, or license at submit", async () => {
		expect((await submitEntry({ title: "Bad\nTitle" })).res.status).toBe(400);
		expect((await submitEntry({ author: "Bad\rAuthor" })).res.status).toBe(400);
		expect((await submitEntry({ license: "MIT\nLicense" })).res.status).toBe(400);
	});

	it("rejects duplicate submission with 409 Conflict", async () => {
		const id = crypto.randomUUID();
		const first = await submitEntry({ id, ip: "198.51.100.10" });
		expect(first.res.status).toBe(200);
		const second = await submitEntry({ id, ip: "198.51.100.11" });
		expect(second.res.status).toBe(409);
		const body = (await second.res.json()) as { error: string };
		expect(body.error).toContain("already exists");
	});

	it("requires ADMIN_KEY to be configured with at least 16 characters", async () => {
		const shortKey = "short-key-12345";
		const originalAdminKey = env.ADMIN_KEY;
		try {
			(env as unknown as { ADMIN_KEY: string }).ADMIN_KEY = shortKey;
			const res = await callWorker(
				new Request("https://store.example.com/admin/requests", {
					headers: { "x-admin-key": shortKey, "cf-connecting-ip": "198.51.100.20" },
				}),
			);
			expect(res.status).toBe(500);

			(env as unknown as { ADMIN_KEY: string }).ADMIN_KEY = "";
			const resEmpty = await callWorker(
				new Request("https://store.example.com/admin/requests", {
					headers: { "x-admin-key": "", "cf-connecting-ip": "198.51.100.21" },
				}),
			);
			expect(resEmpty.status).toBe(500);
		} finally {
			(env as unknown as { ADMIN_KEY: string }).ADMIN_KEY = originalAdminKey;
		}
	});

	it("serves the review page with a CSP whose style hash matches and no referrer", async () => {
		const mock = mockResendEmail();
		await submitEntry();
		const res = await callWorker(new Request(`https://store.example.com/admin/review/${mock.getToken()}`));
		const csp = res.headers.get("content-security-policy") ?? "";
		expect(csp).toContain("frame-ancestors 'none'");
		expect(res.headers.get("referrer-policy")).toBe("no-referrer");
		expect(res.headers.get("x-content-type-options")).toBe("nosniff");
		const style = (await res.text()).match(/<style>([\s\S]*?)<\/style>/)?.[1] ?? "";
		const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(style));
		const hash = btoa(String.fromCharCode(...new Uint8Array(digest)));
		expect(csp).toContain(`'sha256-${hash}'`);
	});
});
