declare module "bun:ffi" {
  export const FFIType: {
    readonly i32: unknown;
    readonly ptr: unknown;
  };
  export function dlopen(
    path: string,
    symbols: Record<string, { args: unknown[]; returns: unknown }>,
  ): { symbols: Record<string, (...args: unknown[]) => number> };
}
