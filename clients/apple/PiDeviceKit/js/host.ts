// The device host's provider sign-in: the server's `/provider-auth/*` routes and `ProviderAuthManager` over pi-ai's
// model runtime, with the app's Keychain as the credential store (HostCredentialStore) and the app's loopback
// listener as the browser callback (node-http.ts). One host runtime answers these; sessions run in their own.
import type { MutableModels } from "@earendil-works/pi-ai/models";
import { HttpStatusError } from "../../../../server/src/http-status-error.ts";
import { handleProviderAuthRoute } from "../../../../server/src/provider-auth/http-routes.ts";
import { ProviderAuthManager } from "../../../../server/src/provider-auth/provider-auth-manager.ts";
import type { ProviderAuthProviderStatus } from "../../../../server/src/provider-auth/types.ts";
import { BUILT_IN_PROVIDERS, type CustomEndpointConfig, CustomEndpointRegistry, createDeviceModels } from "./pi.ts";

/** A custom endpoint as the host stores it, with the destination the host worked out from its base URL. */
type HostCustomEndpoint = CustomEndpointConfig & { destination?: unknown };

type HostConfig = {
	/** This installation's random id (a UUID), sent as OpenAI's agent host id. */
	deviceId: string;
	customEndpoints?: HostCustomEndpoint[];
	/** Every built-in provider's base URL, for tests against a local stub. */
	baseUrl?: string;
};

type Host = {
	models: MutableModels;
	manager: ProviderAuthManager;
	endpoints: CustomEndpointRegistry;
	endpointDestinations: Map<string, unknown>;
};

let host: Host | undefined;

function requireHost(): Host {
	if (!host) throw new Error("PiDevice.hostOpen has not run");
	return host;
}

function setEndpoints(active: Host, endpoints: HostCustomEndpoint[] | undefined): void {
	active.endpoints.apply(active.models, endpoints);
	active.endpointDestinations = new Map(
		(endpoints ?? []).flatMap((endpoint) =>
			endpoint.destination === undefined ? [] : [[endpoint.id.trim(), endpoint.destination] as const],
		),
	);
}

async function hostOpen(json: string): Promise<string> {
	if (host) throw new Error("PiDevice host is already open");
	const config = JSON.parse(json) as HostConfig;
	const models = createDeviceModels(Object.keys(BUILT_IN_PROVIDERS), config.baseUrl, (providerId) =>
		__native.emit("credential-changed", JSON.stringify({ providerId })),
	);
	const manager = new ProviderAuthManager({
		modelRuntime: {
			getProviders: () => models.getProviders(),
			getProvider: (providerId: string) => models.getProvider(providerId),
			login: (...args: Parameters<MutableModels["login"]>) => models.login(...args),
			logout: (...args: Parameters<MutableModels["logout"]>) => models.logout(...args),
			listCredentials: () => listCredentials(),
		} as unknown as ConstructorParameters<typeof ProviderAuthManager>[0]["modelRuntime"],
		getDeviceId: () => config.deviceId,
		oauthLaunch: { serverBrowser: false, phoneLoopbackCallback: true },
	});
	host = { models, manager, endpoints: new CustomEndpointRegistry(), endpointDestinations: new Map() };
	setEndpoints(host, config.customEndpoints);
	return "{}";
}

function listCredentials(): Promise<Array<{ providerId: string; type: "api_key" | "oauth" }>> {
	return new Promise((resolve, reject) => {
		__native.credentialList((error, listJson) => {
			if (error) reject(new Error(error));
			else resolve(JSON.parse(listJson ?? "[]"));
		});
	});
}

/** Replaces the host's custom endpoints. */
async function hostSetCustomEndpoints(json: string): Promise<string> {
	setEndpoints(requireHost(), JSON.parse(json) as HostCustomEndpoint[]);
	return "{}";
}

/**
 * A custom endpoint needs no key, takes an optional one, and sends text where the host's destination says;
 * the server's manager knows none of that, so its status rows say so here.
 */
function endpointStatus(active: Host, status: ProviderAuthProviderStatus): ProviderAuthProviderStatus {
	if (!active.endpoints.ids.has(status.id)) return status;
	const destination = active.endpointDestinations.get(status.id) as ProviderAuthProviderStatus["destination"];
	return { ...status, supportsApiKey: true, authenticated: true, ...(destination ? { destination } : {}) };
}

/** Answers one `/provider-auth/*` request `{method, path, body}` as `{status, body}`. */
async function hostRequest(json: string): Promise<string> {
	const active = requireHost();
	const request = JSON.parse(json) as { method: string; path: string; body?: string | null };
	const readBody = async (): Promise<Record<string, unknown>> => {
		if (!request.body) return {};
		try {
			const parsed = JSON.parse(request.body) as unknown;
			if (parsed && typeof parsed === "object" && !Array.isArray(parsed)) return parsed as Record<string, unknown>;
		} catch {
			// Answered below; the body may hold a key, so it is never quoted.
		}
		throw new HttpStatusError(400, "Invalid request body");
	};
	try {
		const answer = await handleProviderAuthRoute(active.manager, request.method.toUpperCase(), request.path, readBody);
		if (!answer) return JSON.stringify({ status: 404, body: { error: "Route not supported on this device" } });
		if (request.path === "/provider-auth/status") {
			const { providers } = answer.body as { providers: ProviderAuthProviderStatus[] };
			answer.body = { providers: providers.map((status) => endpointStatus(active, status)) };
		}
		return JSON.stringify(answer);
	} catch (error) {
		if (error instanceof HttpStatusError) {
			return JSON.stringify({ status: error.status, body: { error: error.message } });
		}
		console.error(`provider-auth ${request.method} ${request.path} failed: ${String(error)}`);
		return JSON.stringify({ status: 500, body: { error: "Internal error" } });
	}
}

/** Request auth for a provider as a session would resolve it (refreshing OAuth); for tests only. */
async function resolveAuth(providerId: string): Promise<string> {
	const auth = await requireHost().models.getAuth(providerId);
	return JSON.stringify(auth?.auth ?? null);
}

Object.assign(globalThis.PiDevice, { hostOpen, hostRequest, hostSetCustomEndpoints });
Object.assign((globalThis as Record<string, unknown>).__PiDeviceInternal as object, { resolveAuth });
