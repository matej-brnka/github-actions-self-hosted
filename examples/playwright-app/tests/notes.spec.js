import { expect, test } from '@playwright/test';

test('a note is saved and survives a reload', async ({ page }) => {
  // Browsers run in parallel against one database, so every note is unique.
  const note = `note ${crypto.randomUUID()}`;
  await page.goto('/');
  await page.getByLabel('Note').fill(note);
  await page.getByRole('button', { name: 'Add' }).click();
  await expect(page.getByRole('listitem').filter({ hasText: note })).toBeVisible();
  await page.reload();
  await expect(page.getByRole('listitem').filter({ hasText: note })).toBeVisible();
});
