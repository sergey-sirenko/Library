program UpdaterProbe;

{$mode objfpc}{$H+}
{$R ../resources/asInvoker.rc}

uses
  Classes, SysUtils;

var
  Marker: TFileStream;
begin
  Marker := TFileStream.Create(ParamStr(0) + '.started', fmCreate);
  Marker.Free;
end.
