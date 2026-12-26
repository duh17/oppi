// The shape of `credentials.js` (`credentials-entry.ts`).
export type ProtectedRoots = {
  home: string;
  dataDir: string | null;
  agentDir: string | null;
  credentialDirs?: readonly string[];
  roamDataDirs?: readonly string[];
};
export declare function isCredentialPath(absolutePath: string, roots: ProtectedRoots): boolean;
export declare function hasHomeCredentialName(absolutePath: string): boolean;
