{ tuigreet }:

# Патч меняет рамку tuigreet с Unicode-псевдографики (┌─┐│└┘) на
# Win98-ASCII: + на углах, - и | на сторонах. Патч применяется к исходникам
# nixpkgs-пакета tuigreet 0.11.2; поведение и аргументы не меняются.
tuigreet.overrideAttrs (old: {
  patches = (old.patches or [ ]) ++ [ ./tuigreet-ascii-border.patch ];
})
