import { execFile } from 'node:child_process';
import { watch } from 'node:fs';
import { defineConfig } from 'vite';
import react from '@vitejs/plugin-react';
import tailwindcss from '@tailwindcss/vite';
import type { IBuildMetadata } from '../../packages/config/src/index';
import { buildMetadata } from '../../packages/config/src/index';

// Whether Linux has a file watch to spare. Other programs can use up every watch the user is allowed, and Vite then
// crashes with ENOSPC instead of watching the frontend.
function canWatchFiles(): boolean {
  try {
    watch('src').close();
    return true;
  }
  catch (error) {
    if ((error as NodeJS.ErrnoException).code === 'ENOSPC') {
      return false;
    }
    throw error;
  }
}

// Runs git in this checkout and returns its output, reporting a failure so a missing local commit value is visible.
function runGit(args: string[]): Promise<string | undefined> {
  return new Promise((resolve) => {
    execFile('git', args, (error, stdout) => {
      if (error) {
        console.warn(`Could not read build metadata with git ${args.join(' ')}: ${error.message}`);
        resolve(undefined);
        return;
      }
      const value = stdout.trim();
      if (value.length === 0) {
        console.warn(`git ${args.join(' ')} returned no value for the build metadata.`);
        resolve(undefined);
        return;
      }
      resolve(value);
    });
  });
}

// The commit and date for a local development build, read from git when the checked-in metadata has no stamp.
async function devBuildMetadata(): Promise<IBuildMetadata | undefined> {
  if (buildMetadata.commitHash !== 'dev') {
    return undefined;
  }
  const commitHash = await runGit(['rev-parse', 'HEAD']);
  const buildDate = await runGit(['show', '-s', '--format=%cd', '--date=format:%d %b %Y %H:%M:%S %z', 'HEAD']);
  if (!commitHash || !buildDate) {
    return undefined;
  }
  return {
    ...buildMetadata,
    commitHash,
    buildDate,
  };
}

const useWatchPolling = !canWatchFiles();
if (useWatchPolling) {
  console.warn('No file watches left on this machine, so Vite checks the frontend for changes by polling.');
}

// https://vitejs.dev/config/
export default defineConfig(async () => {
  const localBuildMetadata = await devBuildMetadata();
  const define = localBuildMetadata
    ? {
        __PHOTOSPHERE_BUILD_METADATA__: JSON.stringify(localBuildMetadata),
      }
    : {};
  return {
    plugins: [
      react(),
      // Tailwind's optimiser is off so MUI's CSS layer keeps its order against Tailwind's.
      tailwindcss({
        optimize: false,
      }),
    ],
    define,
    server: {
      watch: {
        usePolling: useWatchPolling,
      },
    },
    base: './',
    build: {
      sourcemap: false, // The page is embedded in the app, so there is nowhere to serve a source map from
      minify: false, // Disable minification for better error messages
      outDir: 'dist',
      emptyOutDir: true,
      chunkSizeWarningLimit: Infinity, // Disable chunk size warnings
    },
  };
});
