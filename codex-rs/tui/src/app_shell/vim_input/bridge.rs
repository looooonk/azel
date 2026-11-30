use crate::app_shell::slash_commands::SLASH_COMMANDS;

pub(super) fn script() -> String {
    let argument_commands = SLASH_COMMANDS
        .iter()
        .filter(|command| command.accepts_arguments())
        .flat_map(|command| command.names)
        .map(|name| format!("'{name}'"))
        .collect::<Vec<_>>()
        .join(", ");
    let no_argument_commands = SLASH_COMMANDS
        .iter()
        .filter(|command| !command.accepts_arguments())
        .flat_map(|command| command.names)
        .map(|name| format!("'{name}'"))
        .collect::<Vec<_>>()
        .join(", ");

    format!(
        r#"set nomodeline
silent execute 'edit ' . fnameescape($AZEL_VIM_INPUT)

function! s:IsAzelInputBuffer() abort
  return !empty($AZEL_VIM_INPUT) && expand('%:p') ==# fnamemodify($AZEL_VIM_INPUT, ':p')
endfunction

let s:RustWhitespaceAtom = '\%(\%u0009\|\%u000a\|\%u000b\|\%u000c\|\%u000d\|\%u0020\|\%u0085\|\%u00a0\|\%u1680\|\%u2000\|\%u2001\|\%u2002\|\%u2003\|\%u2004\|\%u2005\|\%u2006\|\%u2007\|\%u2008\|\%u2009\|\%u200a\|\%u2028\|\%u2029\|\%u202f\|\%u205f\|\%u3000\)'

function! s:CodexSubmit() abort
  try
    silent write
    call writefile(['submit'], $AZEL_VIM_ACTION)
    qall!
  catch
    call delete($AZEL_VIM_ACTION)
    echoerr v:exception
  endtry
endfunction

function! s:RefreshSlashCommandHighlight() abort
  if !s:IsAzelInputBuffer()
    return
  endif

  silent! syntax clear AzelSlashCommand
  let l:text = join(getline(1, '$'), "\n")
  let l:start = matchend(l:text, '^' . s:RustWhitespaceAtom . '*')
  if l:start < 0 || l:start == strlen(l:text)
    return
  endif

  let l:remaining = strpart(l:text, l:start)
  if strcharpart(l:remaining, 0, 1) !=# '/'
    return
  endif
  let l:boundary = match(l:remaining, s:RustWhitespaceAtom)
  let l:command = l:boundary < 0 ? l:remaining : strpart(l:remaining, 0, l:boundary)
  let l:valid = index([{argument_commands}], l:command) >= 0
  if !l:valid && index([{no_argument_commands}], l:command) >= 0
    let l:tail = strpart(l:remaining, strlen(l:command))
    let l:valid = matchend(l:tail, '^' . s:RustWhitespaceAtom . '*') == strlen(l:tail)
  endif
  if !l:valid
    return
  endif

  let l:prefix = strpart(l:text, 0, l:start)
  let l:line = count(l:prefix, "\n") + 1
  let l:column = l:start - strridx(l:prefix, "\n")

  execute printf('syntax match AzelSlashCommand /\%%%dl\%%%dc%s/ containedin=ALL', l:line, l:column, escape(l:command, '/\'))
endfunction

function! s:ConfigureAzelInputBuffer() abort
  if !s:IsAzelInputBuffer()
    return
  endif

  setlocal noswapfile nobackup nowritebackup noundofile nomodeline fileformat=unix
  command! -buffer Codex call <SID>CodexSubmit()
  nnoremap <silent><buffer> <C-J> :Codex<CR>
  highlight default link AzelSlashCommand Statement
  call s:RefreshSlashCommandHighlight()
endfunction

augroup AzelVimInputBridge
  autocmd!
  autocmd VimEnter * call <SID>ConfigureAzelInputBuffer()
  autocmd BufWinEnter * call <SID>ConfigureAzelInputBuffer()
  autocmd TextChanged,TextChangedI * call <SID>RefreshSlashCommandHighlight()
augroup END

call s:ConfigureAzelInputBuffer()
echo 'Ctrl-J or :Codex sends this buffer to Azel'
"#
    )
}

#[cfg(test)]
#[path = "bridge_tests.rs"]
mod tests;
