import { useSyncExternalStore } from 'react';
import { appModel, type AppState } from '../state/model';

export function useModel(): AppState {
  return useSyncExternalStore(appModel.subscribe, appModel.getSnapshot);
}
