import { defineConfig } from 'vitest/config';

export default defineConfig({
  test: {
    // scrypt-based admin provisioning can exceed vitest's 5s default when
    // several workers share CPU; keep the full suite deterministic.
    testTimeout: 15_000,
  },
});
