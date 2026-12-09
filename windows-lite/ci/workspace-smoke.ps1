# Called inside the existing authenticated HTTPS/WSS smoke. No test hooks in the client.
function Confirmed-Text([string[]]$visible, [string]$expected) {
    $expected.Length -gt 0 -and $visible -ccontains $expected
}
function Operation-Delta([string[]]$events,[string[]]$baseline,[string]$name) {
    if($events.Count -lt $baseline.Count){throw 'workspace_operation_log_replaced'}
    for($i=0; $i -lt $baseline.Count; $i++) {
        if($events[$i] -cne $baseline[$i]){throw 'workspace_operation_log_replaced'}
    }
    $count=0
    for($i=$baseline.Count; $i -lt $events.Count; $i++){if($events[$i] -ceq $name){$count++}}
    return $count
}
function DocDialog($owner,$button,$title,$path){
    $b=Wait-For {foreach($h in [WinSmoke]::VisibleOrder($owner,'Button')){if([WinSmoke]::Read($h) -eq $button -and [WinSmoke]::IsWindowEnabled($h)){return $h}}} 'document_action'
    [WinSmoke]::AsyncClick($b)
    $dialog=Wait-For {Visible-Window $title} 'document_dialog'
    $field=Wait-FormControls 'picker' $dialog $owner 'document_file_name'
    $edit=[IntPtr]([long]$field.handles[0])
    [WinSmoke]::SetFormText($dialog,$edit,$proc.Id,0,$false,$path)
    $accept=Wait-FormControls 'confirm' $dialog $owner 'document_accept_button'
    [WinSmoke]::AsyncClick([IntPtr]([long]$accept.handles[0]))
    $null=Wait-For {![WinSmoke]::IsWindowVisible($dialog)} 'document_dialog_closed'
}
function Test-NativeWorkspace([string]$replacement) {
    $operations=Join-Path $env:SHIFR_FIXTURE_DIR 'workspace-ops.json'
    $baseline=@(Get-Content -Raw -LiteralPath $operations | ConvertFrom-Json)
    function Window($name) { Wait-For { Visible-Window $name } "workspace_window_$name" }
    function Open-Editor($button,$title) { Click-Button $desk $button 'open_workspace_form'; Window $title }
    function Set-Field($win,$index,$value) {
        $controls=[WinSmoke]::VisibleOrder($win,'Edit')
        if($index -ge $controls.Count){throw "missing_form_field_$index"}
        [WinSmoke]::Text($controls[$index],$value)
    }
    function Choose($win,$class,$prefix){$null=Wait-For { [WinSmoke]::Pick($win,$class,$prefix) } 'choose_native_row'}
    function Member($win,$prefix,$selected){if(![WinSmoke]::MultiPick($win,$prefix,$selected)){throw 'missing_membership_option'}}
    function Wait-Operation($event,$number){
        $null=Wait-For {
            try{ $all=@(Get-Content -Raw -LiteralPath $operations | ConvertFrom-Json -ErrorAction Stop) } catch{return $false}
            return (Operation-Delta $all $baseline $event) -eq $number
        } "server_observed_$event"
    }
    function Confirm-Command($owner,$label,$expected,[scriptblock]$beforeAnswer,$answer=6){
        $btn=Wait-For {foreach($h in [WinSmoke]::VisibleOrder($owner,'Button')){if([WinSmoke]::Read($h) -eq $label -and [WinSmoke]::IsWindowEnabled($h)){return $h}}} 'confirmed_action'
        [WinSmoke]::AsyncClick($btn);$question=Window 'Подтверждение'
        $text=@(foreach($h in [WinSmoke]::VisibleOrder($question,'Static')){[WinSmoke]::Read($h)})
        if(!(Confirmed-Text $text $expected)){throw 'unexpected_confirmation_text'}
        if($beforeAnswer){ & $beforeAnswer }
        [WinSmoke]::AsyncClick([WinSmoke]::GetDlgItem($question,$answer)) # IDYES=6, IDNO=7
        $null=Wait-For {![WinSmoke]::IsWindowVisible($question)} 'confirmation_closed'
    }
    function Saved($win,$event,$number=1){
        Click-Button $win 'Сохранить' 'submit_workspace_form'; Wait-Operation $event $number
        $null=Wait-For {![WinSmoke]::IsWindowVisible($win)} 'form_closed'
    }

    $null=Wait-For {Find-Text 'Test history' $chat} 'admin_authenticated_history'
    $null=Wait-For {[WinSmoke]::IsWindowEnabled($compose)} 'admin_composer'
    [WinSmoke]::Text($compose,'synthetic unsent admin draft')
    Click-Button $chat 'Разделы…' 'workspace_open'
    $desk=Window 'Рабочее пространство'
    Choose $desk 'ListBox' 'Папка: Справочник'
    Click-Button $desk 'Аудит' 'audit_open'
    Choose $desk 'ListBox' '2026-11-19T10:00:00Z · Вход'
    Click-Button $desk 'Раньше' 'older_audit_page'
    Choose $desk 'ListBox' '2026-11-19T10:00:00Z · Создание комнаты'
    $null=Wait-For {Find-Text 'Старое событие' $desk} 'older_audit_detail'
    Click-Button $desk 'Отделы' 'department_list'
    $form=Open-Editor 'Новый отдел' 'Новый отдел'; Set-Field $form 0 'Проект';Set-Field $form 1 'project'
    Member $form 'qa_user' $true
    # The writer loses its HTTP cookie and WSS even if the save response never reaches it.
    $ackGate=Join-Path $env:SHIFR_FIXTURE_DIR 'hold-self-edit-ack'
    $ackRelease=Join-Path $env:SHIFR_FIXTURE_DIR 'release-self-edit-ack'
    $null=New-Item -ItemType File -Path $ackGate
    try {
        Click-Button $form 'Сохранить' 'submit_self_membership_edit'
        $null=Wait-For {Test-Path -LiteralPath (Join-Path $env:SHIFR_FIXTURE_DIR 'self-edit-committed')} 'self_edit_committed_without_reply'
        $null=Window 'Шифр-связь — Вход'
    } finally { $null=New-Item -ItemType File -Path $ackRelease; Remove-Item -LiteralPath $ackGate }
    Wait-Operation 'department.create' 1
    if([WinSmoke]::IsWindowVisible($chat) -or [WinSmoke]::IsWindowVisible($desk) -or
       [WinSmoke]::IsWindowVisible($form) -or [WinSmoke]::Read($history) -ne '' -or
       [WinSmoke]::Read($compose) -ne ''){ throw 'revoked_private_controls_not_cleared' }
    foreach($c in [WinSmoke]::Children($chat,'ComboBox')){
        if([WinSmoke]::Number($c,0x146).ToInt64() -ne 0){throw 'revoked_picker_not_empty'}
    }
    $chat=Connect-SmokeAccount 'qa_user'
    $null=Wait-For {Find-Text 'Test history' $chat} 'fresh_session_history'
    if([WinSmoke]::Read($compose) -ne ''){throw 'draft_survived_revocation'}
    Click-Button $chat 'Разделы…' 'workspace_after_new_login'
    $desk=Window 'Рабочее пространство'
    Choose $desk 'ListBox' 'Папка: Справочник' # Wait for the post-login authorized catalog.
    Click-Button $desk 'Отделы' 'department_after_new_login'
    Choose $desk 'ListBox' 'Проект'; $form=Open-Editor 'Изменить' 'Изменить отдел';Set-Field $form 0 'Проектный отдел';Saved $form 'department.update'
    Choose $desk 'ListBox' 'Проектный отдел';$form=Open-Editor 'Изменить' 'Изменить отдел'
    Click-Button $form 'Сохранить' 'unchanged_department_is_not_submitted'
    $null=Wait-For { Static-Contains $form 'Нет изменений для сохранения.' } 'no_op_department_stays_open'
    Wait-Operation 'department.update' 1
    Member $form 'colleague' $true;Saved $form 'department.update' 2
    Choose $desk 'ListBox' 'Проектный отдел'
    $null=Wait-For { (Find-Text 'colleague' $desk) -and (Find-Text 'qa_user' $desk) } 'membership_only_department_save'
    Click-Button $desk 'Сотрудники' 'account_list';$form=Open-Editor 'Новый аккаунт' 'Новый аккаунт'
    Set-Field $form 0 'qa_new';Set-Field $form 1 ([Guid]::NewGuid().ToString('N'));Member $form 'Проектный отдел' $true;Saved $form 'user.create'
    Choose $desk 'ListBox' 'qa_new';$form=Open-Editor 'Изменить' 'Изменить аккаунт';Choose $form 'ComboBox' 'Модератор';Saved $form 'user.update'
    Choose $desk 'ListBox' 'qa_new · Модератор'
    # Membership-only POST from an actual stale form must not restore role/active.
    $form=Open-Editor 'Изменить' 'Изменить аккаунт';Member $form 'Смена' $true
    $holdDirectory=Join-Path $env:SHIFR_FIXTURE_DIR 'hold-directory-hints'
    $null=New-Item -ItemType File -Path $holdDirectory
    try { Edit-FromPeer 'restrict-account' } finally { Remove-Item -LiteralPath $holdDirectory }
    Saved $form 'user.update' 3 # GUI role edit, independent restriction, GUI membership edit.
    Choose $desk 'ListBox' 'qa_new · Сотрудник · заблокирован'
    $null=Wait-For { (Find-Text '#ops' $desk) -and (Find-Text '#project' $desk) } 'membership_changed_without_restoring_stale_account_fields'
    # A password-only save must retire the employee's live peer; the GUI tries both passwords after admin logout.
    Choose $desk 'ListBox' 'qa_member · Сотрудник'
    $form=Open-Editor 'Изменить' 'Изменить аккаунт';Set-Field $form 1 $replacement
    Start-FirstDevice 'hold-until-revoked'
    Saved $form 'user.update' 4
    $null=Wait-For { $peer.HasExited } 'member_peer_revoked_by_password_only_edit'
    if($peer.ExitCode -ne 0){throw 'password_edit_did_not_revoke_peer_wss_and_cookie'}
    Click-Button $desk 'Ресурсы' 'library_open'
    $form=Open-Editor 'Новая папка' 'Новая папка';Set-Field $form 0 'Библиотека';Choose $form 'ComboBox' 'Проектный отдел';Saved $form 'folders.create'
    Choose $desk 'ListBox' 'Папка: Библиотека';$form=Open-Editor 'Изменить' 'Изменить папку';Set-Field $form 0 'Книги';Saved $form 'folders.edit'
    Choose $desk 'ListBox' 'Папка: Книги';$form=Open-Editor 'Изменить' 'Изменить папку';Choose $form 'ComboBox' 'Смена · #ops'
    Confirm-Command $form 'Сохранить' 'Доступ к папке «Книги» и всем её материалам изменится: Смена (#ops). Продолжить?' $null 7
    Click-Button $form 'Отмена' 'cancel_folder_audience_edit';Wait-Operation 'folders.edit' 1
    $browserPort=[int](Get-Content -Raw (Join-Path $env:SHIFR_FIXTURE_DIR 'browser-port'))
    $v1="http://127.0.0.1:$browserPort/guide-v1"; $v2="http://127.0.0.1:$browserPort/guide-v2"
    $launches=Join-Path $env:SHIFR_FIXTURE_DIR 'browser-launches'
    $holdHints=Join-Path $env:SHIFR_FIXTURE_DIR 'hold-resource-hints'
    Choose $desk 'ListBox' 'Папка: Книги';$form=Open-Editor 'Новый материал' 'Новый материал'
    $tags='["Research, Development","QA","QA","[помощь]; R&D!"]'
    Set-Field $form 0 'Памятка';Set-Field $form 1 'Тестовое описание';Set-Field $form 2 'Инструкция';Set-Field $form 3 $tags;Set-Field $form 5 $v1
    Click-Button $form 'Сохранить' 'no_implicit_item_folder'
    $null=Wait-For { Static-Contains $form 'Выберите папку назначения.' } 'explicit_folder_required';Wait-Operation 'items.create' 0
    Choose $form 'ComboBox' 'Книги — Проектный отдел';Saved $form 'items.create'
    Choose $desk 'ListBox' '    Памятка';$null=Wait-For { Find-Text $v1 $desk } 'published_link_details'
    $form=Open-Editor 'Изменить' 'Изменить материал'
    if([WinSmoke]::Read([WinSmoke]::VisibleOrder($form,'Edit')[3]) -cne $tags){throw 'ambiguous_tag_editor_text'}
    Set-Field $form 1 'Изменено только описание';Saved $form 'items.edit'
    Choose $desk 'ListBox' '    Памятка'
    $null=Wait-For { (Find-Text 'Изменено только описание' $desk) -and (Find-Text $tags $desk) } 'description_only_preserved_exact_tags'
    # A real, separately authenticated write changes the open catalog without clicking Refresh.
    Edit-FromPeer 'rename'
    Choose $desk 'ListBox' '    Памятка — обновлена';$null=Wait-For { Find-Text $v1 $desk } 'resource_hint_updated_native_catalog'
    Focus-Window $chat
    $null=Wait-For { $list=[WinSmoke]::Children($desk,'ListBox')[0]; [WinSmoke]::Number($list,0x18B).ToInt64() -eq 0 -and !(Find-Text $v1 $desk) } 'background_catalog_and_link_cleared'
    Focus-Window $desk
    Choose $desk 'ListBox' '    Памятка — обновлена';$null=Wait-For { Find-Text $v1 $desk } 'foreground_catalog_reloaded'
    # Withhold the hint, but commit a normal HTTPS edit while the old native confirmation is open.
    $null=New-Item -ItemType File -Path $holdHints
    try { Confirm-Command $desk 'Открыть ссылку ↗' "Открыть ссылку во внешнем браузере?`r`n$v1" { Edit-FromPeer 'change-link' } }
    finally { Remove-Item -LiteralPath $holdHints }
    $null=Wait-For { Static-Contains $desk 'Ссылка изменилась или недоступна.' } 'changed_link_denied'
    if(Test-Path -LiteralPath $launches){throw 'stale_link_launched'}
    Choose $desk 'ListBox' '    Памятка — обновлена';$null=Wait-For { Find-Text $v2 $desk } 'changed_link_requires_reselection'
    Confirm-Command $desk 'Открыть ссылку ↗' "Открыть ссылку во внешнем браузере?`r`n$v2"
    $null=Wait-For { (Test-Path -LiteralPath $launches) -and (@(Get-Content -LiteralPath $launches) -ccontains 'guide-v2') } 'external_browser_opened_current_loopback_url'
    Focus-Window $desk
    Choose $desk 'ListBox' '    Памятка — обновлена'
    # Replace the link with private staged bytes using the OS picker, then download via Save As.
    $form=Open-Editor 'Изменить' 'Изменить материал';Choose $form 'ComboBox' 'Файл'
    $source=Join-Path $env:SHIFR_FIXTURE_DIR 'памятка.bin';$dest=Join-Path $env:SHIFR_FIXTURE_DIR 'результат.bin'
    [IO.File]::WriteAllBytes($source,[byte[]](0,127,255,42,1))
    DocDialog $form 'Выбрать файл…' 'Выберите документ до 10 МиБ' $source
    $uploadQuestion='Загрузить файл «памятка.bin»? Папка и аудитория: Книги — Проектный отдел (#project).'
    Confirm-Command $form 'Сохранить' $uploadQuestion { Wait-Operation 'draft.stage' 0 } 7
    Wait-Operation 'draft.stage' 0
    Confirm-Command $form 'Сохранить' $uploadQuestion;Wait-Operation 'items.edit' 4;Wait-Operation 'draft.stage' 1
    Choose $desk 'ListBox' '    Памятка — обновлена';DocDialog $desk 'Скачать файл…' 'Сохранить памятка.bin' $dest
    $null=Wait-For { (Test-Path $dest) -and (Get-FileHash $dest).Hash -ceq (Get-FileHash $source).Hash } 'verify_downloaded_bytes'
    # Keep the existing file while moving the item across a confirmed audience boundary.
    Choose $desk 'ListBox' '    Памятка — обновлена';$form=Open-Editor 'Изменить' 'Изменить материал';Choose $form 'ComboBox' 'Справочник — Вся организация'
    Confirm-Command $form 'Сохранить' 'Новая папка и аудитория материала: Справочник — Вся организация. Продолжить?';Wait-Operation 'items.edit' 5
    # No WSS hint: the submitted delete must carry the revision confirmed *before* this edit.
    Choose $desk 'ListBox' '    Памятка — обновлена';$null=New-Item -ItemType File -Path $holdHints
    try { Confirm-Command $desk 'Удалить' 'Удалить «Памятка — обновлена»?' { Edit-FromPeer 'revise' } }
    finally { Remove-Item -LiteralPath $holdHints }
    $null=Wait-For { Static-Contains $desk 'Материал или его папка изменились.' } 'stale_delete_rejected'
    Choose $desk 'ListBox' '    Памятка — обновлена';$null=Wait-For {Find-Text 'Новая редакция документа' $desk} 'new_revision_preserved';Wait-Operation 'items.delete' 0
    Confirm-Command $desk 'Удалить' 'Удалить «Памятка — обновлена»?';Wait-Operation 'items.delete' 1
    Choose $desk 'ListBox' 'Папка: Книги';Confirm-Command $desk 'Удалить' 'Удалить «Книги»?';Wait-Operation 'folders.delete' 1
    $gate=Join-Path $env:SHIFR_FIXTURE_DIR 'room-directory-mode'
    Set-Content -LiteralPath $gate -Encoding ascii -Value 'omit'
    $form=Open-Editor 'Создать комнату' 'Новая комната';Set-Field $form 0 'Обсуждения';Set-Field $form 1 'discuss';Choose $form 'ComboBox' 'Проектный отдел';Choose $form 'ComboBox' 'Канал';Saved $form 'room.create'
    $null=Wait-For { Static-Contains $chat 'Обновить список» для перехода' } 'confirmed_room_missing_from_catalog'
    Set-Content -LiteralPath $gate -Encoding ascii -Value 'error'
    Click-Button $chat 'Обновить список' 'catalog_only_retry'
    $null=Wait-For { Static-Contains $chat 'Каталог недоступен' } 'directory_temporarily_unavailable'
    Remove-Item -LiteralPath $gate
    Click-Button $chat 'Обновить список' 'recover_confirmed_room'
    $null=Wait-For {foreach($h in [WinSmoke]::VisibleOrder($chat,'Static')){if([WinSmoke]::Read($h) -ceq 'Обсуждения'){return $true}}} 'created_room_open_in_native_chat'
    Wait-Operation 'room.create' 1
    if(@(Get-Content -LiteralPath $launches) -ccontains 'guide-v1'){throw 'stale_guide_ever_opened'}
    Write-Host 'PASS: clean admin re-login, admin forms and audit, catalog-only room retry, resource notification/focus refresh, fresh loopback browser launch, confirmed upload/move, verified bytes and conditional delete'
}
