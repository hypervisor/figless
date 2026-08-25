import { fileURLToPath } from "node:url";
import { dirname, join } from "node:path";

// Tailwind resolves its config relative to the process working directory,
// which is the repo root when the dev harness runs. Point at it explicitly so
// the popup's custom colours resolve wherever the build is started from.
const here = dirname(fileURLToPath(import.meta.url));

export default {
  plugins: {
    tailwindcss: { config: join(here, "tailwind.config.js") },
    autoprefixer: {},
  },
};
