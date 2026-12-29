import 'dart:js_interop';

@JS('CustomEvent')
extension type _ExportEvent._(JSObject _) implements JSObject {
  external _ExportEvent(String type, JSAny options);
}
@JS('window.dispatchEvent')
external bool _dispatch(_ExportEvent event);

void sendExport(String data) {
  _dispatch(_ExportEvent('syncdesk-export', {'detail': data}.jsify()!));
}

@JS('window.addEventListener')
external void _listen(String type, JSFunction handler);
@JS('window.removeEventListener')
external void _remove(String type, JSFunction handler);
extension type _DropEvent._(JSObject _) implements JSObject {
  external JSString get detail;
}

// Only a short-lived claim ticket crosses into Flutter, never system paths.
void Function() listenDrops(void Function(String) receive) {
  final handler = ((_DropEvent e) => receive(e.detail.toDart)).toJS;
  _listen('syncdesk-drop', handler);
  return () => _remove('syncdesk-drop', handler);
}
