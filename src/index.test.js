import { test } from 'node:test';
import assert from 'node:assert';
import { slugify } from './index.js';

test('slugify basic', () => {
  assert.strictEqual(slugify('Hello World'), 'hello-world');
});
test('slugify trims separators', () => {
  assert.strictEqual(slugify('  --Café au lait!! '), 'caf-au-lait');
});
