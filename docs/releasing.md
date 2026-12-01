# Выпуск версии

`scripts/release.sh` собирает Archive, подписывает его Developer ID,
нотаризует приложение и DMG, добавляет DMG в `appcast.xml` с подписью EdDSA,
создаёт GitHub Release и пушит обновлённый `appcast.xml` в `main`. Sparkle у
пользователей видит новую версию, как только этот коммит попадает в `main`.

## Один раз на Mac издателя

1. **Сертификат Developer ID Application** команды `3DX8D7L7Y6`.
   Xcode → Settings → Accounts → команда → Manage Certificates → `+` →
   Developer ID Application. Создать его может только Account Holder.
2. **Доступ к нотаризации.** Создайте пароль приложения на
   [account.apple.com](https://account.apple.com) и сохраните его в Связке
   ключей:

   ```bash
   xcrun notarytool store-credentials shepot \
       --apple-id <apple-id> --team-id 3DX8D7L7Y6 --password <пароль-приложения>
   ```

   Другое имя профиля можно передать через `SHEPOT_NOTARY_PROFILE`.
3. **GitHub CLI:** `brew install gh`, затем `gh auth login`.
4. **Ключ EdDSA для Sparkle** уже лежит в Связке ключей
   (`generate_keys --account shepot`). Никогда не создавайте новый: все
   установленные копии отвергнут обновления, подписанные другим ключом.

## Каждая версия

1. В `Shepot/Info.plist` увеличьте `CFBundleShortVersionString` (например,
   `0.2.0`) и `CFBundleVersion` (целое число, всегда больше прошлого: по нему
   Sparkle сравнивает версии).
2. По желанию добавьте описание в `docs/release-notes/<версия>.md`. Оно попадёт
   и в GitHub Release, и в окно обновления Sparkle; без него GitHub соберёт
   описание из коммитов.
3. Закоммитьте (`chore(release): bump to 0.2.0`) и запушьте в `main`.
4. Пробный прогон без публикации — проверяет подпись, нотаризацию и appcast:

   ```bash
   scripts/release.sh --no-publish
   ```

5. Публикация. Скрипт спросит версию ещё раз перед загрузкой на GitHub:

   ```bash
   scripts/release.sh
   ```

Артефакты и логи каждого шага лежат в `build/release/<версия>/`.

## Правила

- Опубликованный DMG не заменяется. Исправление выходит новой версией.
- Публикация идёт только из `main`, синхронизированного с `origin/main`, и
  только для версии, у которой ещё нет тега.
