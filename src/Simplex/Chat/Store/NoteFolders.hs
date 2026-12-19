{-# LANGUAGE CPP #-}
{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE NamedFieldPuns #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE QuasiQuotes #-}
{-# LANGUAGE ScopedTypeVariables #-}

module Simplex.Chat.Store.NoteFolders where

import Control.Monad.Except (ExceptT (..), throwError)
import Control.Monad.IO.Class (liftIO)
import Data.Time (getCurrentTime)
import Simplex.Chat.Store.Shared (StoreError (..), insertedRowId)
import Simplex.Chat.Types (NoteFolder (..), NoteFolderId, User (..))
import Simplex.Messaging.Agent.Protocol (UserId)
import Simplex.Messaging.Agent.Store.AgentStore (firstRow)
import Simplex.Messaging.Agent.Store.DB (BoolInt (..))
import qualified Simplex.Messaging.Agent.Store.DB as DB
#if defined(dbPostgres)
import Database.PostgreSQL.Simple (Only (..))
import Database.PostgreSQL.Simple.SqlQQ (sql)
#else
import Database.SQLite.Simple (Only (..))
import Database.SQLite.Simple.QQ (sql)
#endif

createNoteFolder :: DB.Connection -> User -> ExceptT StoreError IO ()
createNoteFolder db User {userId} = do
  liftIO (DB.query db "SELECT note_folder_id FROM note_folders WHERE user_id = ? LIMIT 1" $ Only userId) >>= \case
    [] -> liftIO $ DB.execute db "INSERT INTO note_folders (user_id) VALUES (?)" (Only userId)
    Only noteFolderId : _ -> throwError $ SENoteFolderAlreadyExists noteFolderId

-- Preserve the first folder as the destination of legacy unqualified commands.
createAdditionalNoteFolder :: DB.Connection -> User -> ExceptT StoreError IO NoteFolderId
createAdditionalNoteFolder db user@User {userId} = do
  _ <- getUserNoteFolderId db user
  liftIO $ do
    DB.execute db "INSERT INTO note_folders (user_id) VALUES (?)" (Only userId)
    insertedRowId db

getUserNoteFolderId :: DB.Connection -> User -> ExceptT StoreError IO NoteFolderId
getUserNoteFolderId db User {userId} =
  ExceptT . firstRow fromOnly SEUserNoteFolderNotFound $
    DB.query db "SELECT note_folder_id FROM note_folders WHERE user_id = ? ORDER BY note_folder_id LIMIT 1" (Only userId)

getNoteFolder :: DB.Connection -> User -> NoteFolderId -> ExceptT StoreError IO NoteFolder
getNoteFolder db User {userId} noteFolderId =
  ExceptT . firstRow toNoteFolder (SENoteFolderNotFound noteFolderId) $
    DB.query
      db
      [sql|
        SELECT
          created_at, updated_at, chat_ts, favorite, unread_chat,
          note_folder_id = (SELECT MIN(f.note_folder_id) FROM note_folders f WHERE f.user_id = nf.user_id)
        FROM note_folders nf
        WHERE user_id = ?
          AND note_folder_id = ?
      |]
      (userId, noteFolderId)
  where
    toNoteFolder (createdAt, updatedAt, chatTs, BI favorite, BI unread, primary) =
      NoteFolder {noteFolderId, primaryVault = Just primary, userId, createdAt, updatedAt, chatTs, favorite, unread}

-- Called inside the same write transaction as the file and chat item inserts.
-- Count persisted attachments across this profile, not the current page or
-- unlinked staging files. After a downgrade only the original vault accepts
-- new entries. Nothing means an additional vault, which is read-only.
-- Text in the primary vault is unlimited even with more than five old files.
freeVaultHasRoom :: DB.Connection -> User -> NoteFolderId -> Int -> IO (Maybe Bool)
freeVaultHasRoom db User {userId} folderId incoming = do
#if defined(dbPostgres)
  _ <- DB.query db "SELECT note_folder_id FROM note_folders WHERE user_id = ? AND note_folder_id = ? FOR UPDATE" (userId, folderId) :: IO [Only NoteFolderId]
#endif
  DB.query db
    [sql|
      SELECT (SELECT COUNT(*) FROM files
              WHERE user_id = ? AND note_folder_id IS NOT NULL AND chat_item_id IS NOT NULL)
      FROM note_folders
      WHERE note_folder_id = ?
        AND note_folder_id = (SELECT MIN(note_folder_id) FROM note_folders WHERE user_id = ?)
    |]
    (userId, folderId, userId) >>= \case
      [Only (stored :: Int)] -> pure $ Just (incoming == 0 || incoming <= 5 - stored)
      _ -> pure Nothing

updateNoteFolderUnreadChat :: DB.Connection -> User -> NoteFolder -> Bool -> IO ()
updateNoteFolderUnreadChat db User {userId} NoteFolder {noteFolderId} unreadChat = do
  updatedAt <- getCurrentTime
  DB.execute db "UPDATE note_folders SET unread_chat = ?, updated_at = ? WHERE user_id = ? AND note_folder_id = ?" (BI unreadChat, updatedAt, userId, noteFolderId)

deleteNoteFolderFiles :: DB.Connection -> UserId -> NoteFolder -> IO ()
deleteNoteFolderFiles db userId NoteFolder {noteFolderId} = do
  DB.execute
    db
    [sql|
      DELETE FROM files
      WHERE user_id = ?
        AND chat_item_id IN (
          SELECT chat_item_id FROM chat_items WHERE user_id = ? AND note_folder_id = ?
        )
    |]
    (userId, userId, noteFolderId)

deleteNoteFolderCIs :: DB.Connection -> User -> NoteFolder -> IO ()
deleteNoteFolderCIs db User {userId} NoteFolder {noteFolderId} =
  DB.execute db "DELETE FROM chat_items WHERE user_id = ? AND note_folder_id = ?" (userId, noteFolderId)
