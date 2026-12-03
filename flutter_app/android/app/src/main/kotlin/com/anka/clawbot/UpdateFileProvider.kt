package com.anka.clawbot

import androidx.core.content.FileProvider

/**
 * Dedicated [FileProvider] subclass for `${applicationId}.updates`.
 *
 * Android's `ActivityManagerService` tracks content providers in `ProviderMap`
 * and `ProcessProviderRecord` keyed by `(packageName, className)`. Declaring
 * two `<provider>` entries with the identical `androidx.core.content.FileProvider`
 * class causes `system_server` to bind both authorities to the first provider
 * instance (`@xml/file_paths`), so cross-process reads of
 * `content://<pkg>.updates/verified_updates/...` fail with
 * `IllegalArgumentException: Unable to find configured root` — which Android's
 * PackageInstaller surfaces as "Parse error / 解析错误".
 */
class UpdateFileProvider : FileProvider()
