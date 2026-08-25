import logger, { Logger } from "loglevel";
import * as semver from "semver";
import { ensureTrailingSlash, withTimeout } from "@figless/shared/utils";
import {
  executeCommand,
  fread,
  isInDevMode,
} from "@figless/api-bindings-wrappers";
import z from "zod";
import { MOST_USED_SPECS } from "./constants.js";
import { LoadLocalSpecError, SpecStoreError } from "./errors.js";

export type SpecFileImport =
  | {
      default: Fig.Spec;
      getVersionCommand?: Fig.GetVersionCommand;
    }
  | {
      default: Fig.Subcommand;
      versions: Fig.VersionDiffMap;
    };

const stringImportCache = new Map<string, unknown>();

export const importString = async (str: string) => {
  if (stringImportCache.has(str)) {
    return stringImportCache.get(str);
  }
  const result = await import(
    /* @vite-ignore */
    URL.createObjectURL(new Blob([str], { type: "text/javascript" }))
  );

  stringImportCache.set(str, result);
  return result;
};

/*
 * Deprecated: eventually will just use importLocalSpec above
 * Load a spec import("{path}/{name}")
 */
export async function importSpecFromFile(
  name: string,
  path: string,
  localLogger: Logger = logger,
): Promise<SpecFileImport> {
  const importFromPath = async (fullPath: string) => {
    localLogger.info(`Loading spec from ${fullPath}`);
    const contents = await fread(fullPath);
    if (!contents) {
      throw new LoadLocalSpecError(`Failed to read file: ${fullPath}`);
    }
    return contents;
  };

  let result: string;
  const joinedPath = `${ensureTrailingSlash(path)}${name}`;
  try {
    result = await importFromPath(`${joinedPath}.js`);
  } catch (_) {
    result = await importFromPath(`${joinedPath}/index.js`);
  }

  return importString(result);
}

/**
 * The `spec:` scheme is served by the figless host from the on-disk spec store.
 * It is only registered on non-"secure" origins, which is where the popup runs.
 */
export const canLoadSpecProtocol = () => window.location.protocol !== "https:";

/**
 * Where compiled specs are read from.
 *
 * Normally the host's `spec:` scheme, which reads the on-disk store. The host
 * can point this somewhere else through `fig.constants.specBaseUrl`, which the
 * browser dev harness uses to serve the same store over http. Only the host
 * sets it — there is no setting for it — so ordinary autocomplete still cannot
 * be pointed at a remote source.
 */
const specBaseUrl = (): string =>
  window.fig?.constants?.specBaseUrl ?? "spec://localhost/";

/**
 * Load a compiled spec from the local spec store.
 *
 * Upstream this had an https fallback to Amazon's spec CDN. figless has no
 * remote spec source at all: the store is populated at install time and
 * refreshed only by an explicit `figless update-specs`, so ordinary
 * autocomplete never touches the network.
 */
export async function importFromSpecStore<T = SpecFileImport>(
  name: string,
): Promise<T> {
  const base = specBaseUrl();
  if (base.startsWith("spec:") && !canLoadSpecProtocol()) {
    throw new SpecStoreError(
      `Cannot load '${name}': the spec: scheme is unavailable on a ${window.location.protocol} origin`,
    );
  }

  return withTimeout(
    20000,
    import(
      /* @vite-ignore */
      `${base}${name}.js`
    ),
  );
}

async function jsonFromSpecStore(path: string): Promise<unknown> {
  const base = specBaseUrl();
  if (base.startsWith("spec:") && !canLoadSpecProtocol()) {
    throw new SpecStoreError(
      `Cannot load '${path}.json': the spec: scheme is unavailable on a ${window.location.protocol} origin`,
    );
  }

  return fetch(`${base}${path}.json`).then((res) => res.json());
}

// TODO: this is a problem for diff-versioned specs
export async function importFromLocalhost<T = SpecFileImport>(
  name: string,
  port: number | string,
): Promise<T> {
  return withTimeout(
    20000,
    import(
      /* @vite-ignore */
      `http://localhost:${port}/${name}.js`
    ),
  );
}

const cachedCLIVersions: Record<string, string | undefined> = {};

export const getCachedCLIVersion = (key: string) =>
  cachedCLIVersions[key] ?? null;

export async function getVersionFromFullFile(
  specData: SpecFileImport,
  name: string,
) {
  // if the default export is a function it is a versioned spec
  if (typeof specData.default === "function") {
    try {
      const storageKey = `cliVersion-${name}`;
      const version = getCachedCLIVersion(storageKey);
      if (!isInDevMode() && version !== null) {
        return version;
      }

      if ("getVersionCommand" in specData && specData.getVersionCommand) {
        const newVersion = await specData.getVersionCommand(executeCommand);
        cachedCLIVersions[storageKey] = newVersion;
        return newVersion;
      }

      const newVersion = semver.clean(
        (
          await executeCommand({
            command: name,
            args: ["--version"],
          })
        ).stdout,
      );
      if (newVersion) {
        cachedCLIVersions[storageKey] = newVersion;
        return newVersion;
      }
    } catch {
      /**/
    }
  }
  return undefined;
}

// TODO: cache this request using SWR strategy
let specIndexRequest:
  | Promise<{
      completions: Set<string>;
      diffVersionedSpecs: Set<string>;
    }>
  | undefined;

export function clearSpecIndex() {
  specIndexRequest = undefined;
}

const INDEX_ZOD = z.object({
  completions: z.array(z.string()),
  diffVersionedCompletions: z.array(z.string()),
});

const createSpecIndexRequest = async () => {
  if (specIndexRequest === undefined) {
    specIndexRequest = jsonFromSpecStore("index")
      .then(INDEX_ZOD.parse)
      .then((index) => ({
        completions: new Set(index.completions),
        diffVersionedSpecs: new Set(index.diffVersionedCompletions),
      }))
      .catch(() => {
        specIndexRequest = undefined;
        return { completions: new Set(), diffVersionedSpecs: new Set() };
      });
  }
  return specIndexRequest;
};

export async function specStoreHasSpec(name: string): Promise<boolean> {
  const { completions } = await createSpecIndexRequest();
  return completions.has(name);
}

export async function isDiffVersionedSpec(name: string): Promise<boolean> {
  const { diffVersionedSpecs } = await createSpecIndexRequest();
  return diffVersionedSpecs.has(name);
}

export async function preloadSpecs(): Promise<SpecFileImport[]> {
  return Promise.all(
    MOST_USED_SPECS.map(async (name) => {
      // TODO: refactor everything to allow the correct diff-versioned specs to be loaded
      // too, now we are only loading the index
      if (await isDiffVersionedSpec(name)) {
        return importFromSpecStore(`${name}/index`);
      }
      return importFromSpecStore(name);
    }).map((promise) => promise.catch((e) => e)),
  );
}
